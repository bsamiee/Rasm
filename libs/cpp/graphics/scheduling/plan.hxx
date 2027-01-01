#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <exception>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <map>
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

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/parameters/vectors.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/kernel.h"

#include "limits.hxx" // IWYU pragma: export
#include "plan.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr auto stands_whole = std::numeric_limits<std::uint32_t>::max();
inline constexpr auto hands_on = std::numeric_limits<std::uint32_t>::max();

// --- [TYPES] ---------------------------------------------------------------------------

enum class Resource : std::uint32_t { none = 0U, last = std::numeric_limits<std::uint32_t>::max() };

struct Field_view;

struct Record {
    std::vector<std::byte> bytes;
    std::vector<scheduling_stage> stages{scheduling_stage_main};

    template <typename... Parts>
        requires(!std::same_as<std::remove_cvref_t<Parts>, Record> && ...)
    explicit Record(Parts&&... parts) {
        constexpr data::outcomes::Overloaded size_of{
            []<std::ranges::sized_range Rows>(Rows& rows) static { return std::ranges::size(rows) * sizeof(std::ranges::range_value_t<Rows>); },
            [](std::ranges::range auto&) static { return 0UZ; },
            []<typename Value>(Value& fields) static
                requires std::same_as<std::remove_cv_t<Value>, Field_view>
            { return fields.size(); },
            [](auto& value) static { return sizeof(value); }
            };
        bytes.reserve((0UZ + ... + size_of(parts)));
        (append(std::forward<Parts>(parts)), ...);
    }

    auto read_by(std::same_as<scheduling_stage> auto... readers) && -> Record {
        stages = {readers...};
        return std::move(*this);
    }

private:
    auto append(const Field_view& fields) -> void;

    template <std::ranges::input_range Items>
    auto append(Items&& items) -> void {
        std::ranges::for_each(std::forward<Items>(items), [this](std::ranges::range_value_t<Items> item) {
#if __has_builtin(__builtin_clear_padding)
            __builtin_clear_padding(&item);
#endif
            bytes.append_range(std::as_bytes(std::span{&item, 1UZ}));
        });
    }

    template <std::ranges::contiguous_range Items>
        requires std::ranges::sized_range<Items>
#if __has_builtin(__builtin_clear_padding)
                 && std::has_unique_object_representations_v<std::ranges::range_value_t<Items>>
#endif
    auto append(Items&& items) -> void {
        bytes.append_range(std::as_bytes(std::span<const std::ranges::range_value_t<Items>>{std::forward<Items>(items)}));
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
    std::vector<scheduling_constant> constants{};
    std::vector<Handle> handles{};
    std::vector<Reach> reach{};
    std::optional<Reach> reached{};
    std::vector<std::uint32_t> planes{};
};

struct Kept {
    Resource previous;
    Resource next;
};

constexpr auto role_mask(std::convertible_to<std::uint64_t> auto... roles) -> std::uint64_t {
    const auto bit = [](std::uint64_t role) static { return role < std::numeric_limits<std::uint64_t>::digits ? std::uint64_t{1U} << role : 0U; };
    return (std::uint64_t{} | ... | bit(static_cast<std::uint64_t>(roles)));
}

template <std::ranges::input_range Roles>
constexpr auto role_mask(Roles&& roles) -> std::uint64_t {
    return std::ranges::fold_left(std::forward<Roles>(roles), std::uint64_t{}, [](std::uint64_t mask, std::uint64_t role) static { return mask | role_mask(role); });
}

constexpr auto includes(std::uint64_t roles, std::uint32_t role) -> bool { return (roles & role_mask(role)) != 0U; }

constexpr auto as_role(std::uint32_t role, scheduling_resource content) -> scheduling_resource {
    content.source = scheduling_source_caller;
    content.role = role;
    return content;
}

constexpr auto plane(scheduling_format format, std::uint32_t width, std::uint32_t height) -> scheduling_resource { return {.format = format, .extent = {width, height, 1U}}; }

constexpr auto step_at(const scheduling_resource& content, std::uint32_t level) -> std::uint32_t {
    const auto step = std::max(content.step, 1U);
    return std::cmp_less_equal(level, std::countl_zero(step)) ? step << level : stands_whole;
}

struct Reference {
    enum class Kind : std::uint8_t { argument, target, counter };

    std::uint32_t resource;
    scheduling_access access;
    Kind kind;

    auto writes() const -> bool { return access != scheduling_access_read; }
};

inline auto references_of(const scheduling_pass& pass [[clang::lifetimebound]]) {
    const auto draw = data::outcomes::borrowed(pass.draw);
    const auto targets = draw ? data::outcomes::borrowed(draw->targets, draw->target_count) : std::span<const scheduling_target>{};
    const auto depth = draw ? data::outcomes::borrowed(draw->depth, 1UZ) : std::span<const scheduling_target>{};
    const auto references = [](Reference::Kind kind) static {
        return std::views::transform([kind](const auto& item) { return Reference{.resource = item.resource, .access = item.access, .kind = kind}; });
    };
    return std::views::concat(data::outcomes::borrowed(pass.arguments, pass.argument_count) | references(Reference::Kind::argument),
               std::views::concat(targets, depth) | references(Reference::Kind::target),
               std::views::single(Reference{.resource = pass.counted, .access = scheduling_access_read, .kind = Reference::Kind::counter}))
           | std::views::filter([](const Reference& item) static { return item.resource != 0U; });
}

template <typename Result>
concept Written_result = requires(const Result& made, std::span<std::byte> room) {
    { made->write(room) } -> std::same_as<std::size_t>;
    { made.error() } -> std::same_as<const scheduling_refusal&>;
};

class Digest {
public:
    auto value() const -> std::uint64_t { return value_; }

    auto add(std::span<const std::byte> bytes) [[clang::lifetimebound]] -> Digest& {
        std::ranges::for_each(std::views::indices((bytes.size() + sizeof(value_) - 1U) / sizeof(value_)), [&](std::size_t index) {
            std::uint64_t word{};
            const auto rest = bytes.subspan(index * sizeof(word));
            std::ranges::copy(rest.first(std::min(rest.size(), sizeof(word))), std::as_writable_bytes(std::span{&word, 1UZ}).begin());
            value_ = std::rotl((value_ ^ word) * 0x9E3779B97F4A7C15U, 32);
        });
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
        : request_{request}, finishes_{request.wanted == 0U || includes(request.wanted, finished)} {
        request_.wanted = request.wanted != 0U ? request.wanted : role_mask(finished);
    }

    Plan(Plan&&) = default;
    auto operator=(Plan&&) -> Plan& = default;
    ~Plan() = default;

    // --- [RESOURCES]

    auto confine(const std::array<std::uint32_t, 3>& extent, std::vector<scheduling_region> regions) -> void { regions_.insert_or_assign(extent, std::move(regions)); }

    auto holds(std::uint32_t role) const -> bool { return includes(request_.held, role); }

    auto wants(std::uint32_t role) const -> bool { return includes(request_.wanted, role); }

    auto picture(scheduling_format format = scheduling_format_any) const -> scheduling_resource { return plane(format, request_.width, request_.height); }

    static constexpr auto spread_over(scheduling_pass pass, const scheduling_resource& output) -> scheduling_pass {
        pass.grid[0] = output.extent[0];
        pass.grid[1] = output.extent[1];
        pass.grid[2] = std::max({pass.grid[2], output.kind == scheduling_resource_kind_volume ? output.extent[2] : 0U, 1U});
        pass.cut = scheduling_axis_flags_all;
        return pass;
    }

    auto required(std::uint32_t role, const scheduling_resource& content) -> Resource { return added(as_role(role, content)); }

    auto supplied(std::uint32_t role, const scheduling_resource& content) -> Resource { return holds(role) ? required(role, content) : Resource::none; }

    auto supplied(std::uint32_t role) -> Resource { return supplied(role, picture()); }

    auto scratch(scheduling_resource content) -> Resource {
        content.source = scheduling_source_scratch;
        return added(content);
    }

    auto result(const scheduling_resource& content) -> Resource { return placed(content).written; }

    auto result(std::uint32_t role, const scheduling_resource& content) -> Resource { return result(as_role(role, content)); }

    auto wanted(std::uint32_t role, const scheduling_resource& content) -> Resource { return wants(role) ? result(role, content) : Resource::none; }

    auto deliver(std::uint32_t role, Resource made) -> void {
        std::ranges::for_each(available(role, made), [role](scheduling_resource& content) { content = as_role(role, content); });
    }

    auto delivered(std::uint32_t role, Resource made) -> Resource {
        deliver(role, made);
        return made != Resource::none && holds(role) ? required(role, resources_[std::to_underlying(made) - 1U]) : made;
    }

    auto delivered(std::uint32_t role, Resource made, std::invocable auto copy) -> Resource { return !wants(role) ? made : available(role, made) ? delivered(role, made) : std::invoke(copy); }

    auto kept(const scheduling_resource& content) -> Kept { return kept(content.role, content); }

    auto kept(std::uint32_t pair, const scheduling_resource& content) -> Kept { return kept(pair, content, content); }

    auto kept(std::uint32_t pair, scheduling_resource next, scheduling_resource previous) -> Kept {
        previous.pair = pair;
        previous.source = scheduling_source_previous;
        previous.earlier = 0U;
        previous.identity = Digest{}.add(std::as_bytes(std::span{&previous, 1UZ})).value();
        next.pair = pair;
        next.source = scheduling_source_next;
        next.identity = previous.identity;
        previous.earlier = next.earlier;
        const auto written = added(next);
        return {.previous = includes(request_.kept, pair) ? added(previous) : Resource::none, .next = written};
    }

    template <std::invocable<Plan&> Make>
    auto prepared(std::uint32_t role, scheduling_resource content, Make make) -> Resource {
        return holds(role) ? required(role, content) : wants(role) ? std::invoke(make, *this) : prepared(std::array{as_role(role, content)}, std::move(make)).front();
    }

    template <std::size_t Count, std::invocable<Plan&> Make>
        requires(Count > 0U)
    auto prepared(const std::array<scheduling_resource, Count>& outputs, Make make) -> std::array<Resource, Count> {
        const auto roles = outputs | std::views::transform(&scheduling_resource::role);
        auto child = std::make_unique<Plan>(scheduling_request{.width = request_.width, .height = request_.height, .held = request_.held, .wanted = role_mask(roles)}, roles.front());
        std::invoke(make, *child);
        const auto identity = child->digest(child->selected(), true);
        groups_.push_back({.plan = std::move(child), .first = resources_.size(), .count = Count});
        std::array<Resource, Count> places{};
        std::ranges::transform(outputs, places.begin(), [&](scheduling_resource content) {
            content.source = scheduling_source_prepared;
            content.identity = identity;
            return added(content);
        });
        return places;
    }

    // --- [PASSES]

    auto run(const scheduling_pass& pass, std::span<const scheduling_resource> outputs, const Reads& reads = {}) -> std::vector<Resource> {
        const auto places = placed(outputs);
        update(pass, places | std::views::transform(&Placed::written), reads, scheduling_access_written);
        return places | std::views::transform(&Placed::read) | std::ranges::to<std::vector>();
    }

    auto run(const scheduling_pass& pass, const scheduling_resource& output, const Reads& reads = {}) -> Resource {
        const auto place = present(output) ? placed(output) : Placed{};
        update(pass, place.written, reads, scheduling_access_written);
        return place.read;
    }

    auto output(const scheduling_pass& pass, std::span<const scheduling_resource> outputs, const Reads& reads = {}) -> void {
        update(pass, placed(outputs) | std::views::transform(&Placed::written), reads, scheduling_access_written);
    }

    auto output(const scheduling_pass& pass, const scheduling_resource& result, const Reads& reads = {}) -> void { output(pass, std::span{&result, 1UZ}, reads); }

    auto update(const scheduling_pass& pass, const std::ranges::sized_range auto& targets, const Reads& reads = {}, scheduling_access access = scheduling_access_updated) -> void {
        std::vector<scheduling_argument> arguments{};
        arguments.reserve(std::ranges::size(targets) + reads.resources.size() + reads.records.size() + reads.handles.size());
        std::array<std::uint32_t, scheduling_argument_kind_buffer + 1U> next{};
        const auto put = [&](Resource resource, scheduling_access how) -> scheduling_argument& {
            auto argument = binding(resource, how);
            argument.slot = next[argument.kind]++;
            return arguments.emplace_back(argument);
        };
        std::ranges::for_each(targets, [&](Resource target) { put(target, access); });
        const auto shown = pass.grid[0] != 0U ? arguments.end() : std::ranges::find_if(arguments, [](const scheduling_argument& argument) static { return argument.resource != 0U; });
        const auto dispatched = shown == arguments.end() ? pass : spread_over(pass, resources_[shown->resource - 1U]);
        std::ranges::for_each(std::views::indices(reads.resources.size()), [&](std::size_t index) {
            auto& argument = put(reads.resources[index], scheduling_access_read);
            argument.plane = index < reads.planes.size() ? reads.planes[index] : 0U;
            const auto place = index < reads.reach.size() ? reads.reach[index] : Reach{};
            std::ranges::copy(reads.reach.empty() ? std::array<std::uint16_t, 2>{} : std::array{counted_from_one(place.across), counted_from_one(place.down)}, std::begin(argument.reach));
        });
        add(dispatched, std::move(arguments), reads);
    }

    auto update(const scheduling_pass& pass, Resource target, const Reads& reads = {}, scheduling_access access = scheduling_access_updated) -> void {
        update(pass, std::span{&target, 1UZ}, reads, access);
    }

    auto add(const scheduling_pass& pass, std::vector<scheduling_argument> arguments, const Reads& reads = {}) -> void {
        const auto slots = reads.records.empty() ? std::vector<std::uint32_t>{} : free_slots(arguments, reads.records);
        const auto bind = [&](std::size_t index, scheduling_argument argument) {
            argument.slot = slots[index];
            std::ranges::for_each(reads.records[index].stages, [&](scheduling_stage stage) {
                argument.stage = stage;
                arguments.push_back(argument);
            });
        };
        const auto stored = [&](std::size_t index) { return !reads.records[index].bytes.empty(); };
        std::ranges::for_each(std::views::indices(reads.records.size()) | std::views::filter(stored), [&](std::size_t index) {
            const auto& bytes = reads.records[index].bytes;
            bind(index, {.kind = scheduling_argument_kind_record, .size = bytes.size(), .bytes = bytes.data()});
        });
        const auto matching = std::uint16_t{!reads.reach.empty()};
        std::ranges::for_each(reads.handles, [&](const Handle& handle) {
            bind(handle.record, {.kind = scheduling_argument_kind_handle, .resource = std::to_underlying(handle.texture), .reach = {matching, matching}, .offset = handle.offset});
        });
        auto stated = pass;
        stated.arguments = arguments.data();
        stated.argument_count = arguments.size();
        stated.constants = reads.constants.data();
        stated.constant_count = reads.constants.size();
        steps_.push_back(copied(own_, stated, std::identity{}));
        reached_.push_back(reads.reached);
    }

    auto binding(Resource resource, scheduling_access access = scheduling_access_read, std::uint32_t slot = 0U, scheduling_stage stage = scheduling_stage_main) const -> scheduling_argument {
        const auto place = std::to_underlying(resource);
        const auto kind = place != 0U && resources_[place - 1U].kind == scheduling_resource_kind_buffer ? scheduling_argument_kind_buffer : scheduling_argument_kind_texture;
        return {.kind = kind, .slot = slot, .resource = place, .access = access, .stage = stage};
    }

    auto bound(std::span<const scheduling_argument> before, Resource resource, scheduling_access access = scheduling_access_read) const -> scheduling_argument {
        auto argument = binding(resource, access);
        argument.slot = static_cast<std::uint32_t>(std::ranges::count(before, argument.kind, &scheduling_argument::kind));
        return argument;
    }

    // --- [STORAGE]

    auto write(std::span<std::byte> storage) const -> std::size_t {
        Arena arena{storage, sizeof(scheduling_plan)};
        const auto plan = written(arena);
        const auto fits = arena.used() != 0U && arena.used() <= storage.size();
        std::ranges::copy(std::as_bytes(std::span{&plan, 1UZ}).first(fits ? sizeof(plan) : 0U), storage.begin());
        return arena.used();
    }

private:
    struct Placed {
        Resource written;
        Resource read;
    };

    struct Selection {
        std::vector<std::uint32_t> steps;
        std::vector<std::uint32_t> places;
    };

    struct Group {
        std::unique_ptr<Plan> plan;
        std::size_t first;
        std::size_t count;
    };

    struct Window {
        std::array<std::uint32_t, 2> reach;
        std::uint32_t step;
    };

    static constexpr auto record_alignment = 16UZ;

    class Arena {
    public:
        Arena(std::span<std::byte> room [[clang::lifetimebound]], std::size_t used)
            : room_{room}, used_{used} {}

        auto used() const -> std::size_t { return used_; }

        auto store(std::span<const std::byte> bytes, std::size_t alignment) -> std::span<std::byte> {
            const auto before = used_;
            const auto padding = (alignment - before % alignment) % alignment;
            const auto remaining = std::numeric_limits<std::size_t>::max() - before;
            used_ = before != 0U && padding <= remaining && bytes.size() <= remaining - padding ? before + padding + bytes.size() : 0UZ;
            const auto room = used_ != 0U && used_ <= room_.size() ? room_.subspan(before, used_ - before) : std::span<std::byte>{};
            const auto place = room.last(std::min(room.size(), bytes.size()));
            std::ranges::fill(room.first(room.size() - place.size()), std::byte{});
            std::ranges::copy(bytes.first(place.size()), place.begin());
            return place;
        }

        auto record(std::span<const std::byte> bytes) -> std::span<std::byte> { return store(bytes, record_alignment); }

        template <typename Row>
        auto rows(const std::vector<Row>& stated) -> std::span<const Row> {
            return kept_in(*this, stated);
        }

    private:
        std::span<std::byte> room_;
        std::size_t used_;
    };

    struct Own {
        std::vector<std::vector<std::byte>> blocks{};

        auto store(std::span<const std::byte> bytes, std::size_t) -> std::span<std::byte> { return bytes.empty() ? std::span<std::byte>{} : std::span{blocks.emplace_back(std::from_range, bytes)}; }

        auto record(std::span<const std::byte> bytes) -> std::span<std::byte> { return store(bytes, record_alignment); }
    };

    struct Hashed {
        Digest digest{};
        bool with_records{};

        auto store(std::span<const std::byte> bytes, std::size_t) -> std::span<std::byte> {
            digest.add(std::uint64_t{bytes.size()}).add(bytes);
            return {};
        }

        auto record(std::span<const std::byte> bytes) -> std::span<std::byte> { return with_records ? store(bytes, record_alignment) : std::span<std::byte>{}; }

        auto rows(std::vector<scheduling_resource> stated) -> std::span<const scheduling_resource> {
            std::ranges::for_each(stated, [this](scheduling_resource& resource) {
                resource.identity = with_records ? resource.identity : 0U;
                resource.earlier = 0U;
            });
            return kept_in(*this, stated);
        }

        auto rows(std::vector<scheduling_pass> stated) -> std::span<const scheduling_pass> {
            std::ranges::fill(stated | std::views::transform(&scheduling_pass::weight), 0.0F);
            return kept_in(*this, stated);
        }
    };

    template <std::ranges::contiguous_range Items, typename Item = std::ranges::range_value_t<Items>>
    static auto kept_in(auto& space, const Items& items) -> std::span<const Item> {
        const auto place = space.store(std::as_bytes(std::span{items}), alignof(Item));
        return place.empty() ? std::span<const Item>{} : data::outcomes::borrowed(static_cast<const Item*>(__builtin_assume_aligned(place.data(), alignof(Item))), place.size() / sizeof(Item));
    }

    static auto copied(auto& space, scheduling_pass pass, std::invocable<std::uint32_t> auto place) -> scheduling_pass {
        const auto named = [&](const char* _Nullable text) {
            const auto size = text != nullptr && *text != '\0' ? std::char_traits<char>::length(text) + 1U : 0UZ;
            return kept_in(space, data::outcomes::borrowed(text, size)).data();
        };
        const auto single = [&](const auto* _Nullable item, auto mapped) { return kept_in(space, data::outcomes::borrowed(item).transform(mapped)).data(); };
        const auto stored = [&](const auto* _Nullable first, std::size_t count, auto mapped) {
            return kept_in(space, data::outcomes::borrowed(first, count) | std::views::transform(mapped) | std::ranges::to<std::vector>()).data();
        };
        std::vector arguments(std::from_range, data::outcomes::borrowed(pass.arguments, pass.argument_count));
        const void* _Nullable from{};
        const void* _Nullable into{};
        std::ranges::for_each(arguments, [&](scheduling_argument& argument) {
            const auto record = data::outcomes::borrowed(static_cast<const std::byte*>(argument.bytes), argument.size);
            const bool fresh = !record.empty() && argument.bytes != from;
            into = fresh ? space.record(record).data() : into;
            from = fresh ? argument.bytes : from;
            argument.bytes = record.empty() ? nullptr : into;
            argument.resource = std::invoke(place, argument.resource);
        });
        const auto target = [&](scheduling_target held) {
            held.resource = std::invoke(place, held.resource);
            return held;
        };
        const auto drawing = [&](scheduling_draw draw) {
            draw.targets = stored(draw.targets, draw.target_count, target);
            draw.depth = single(draw.depth, target);
            draw.vertex = named(draw.vertex);
            draw.object = named(draw.object);
            return draw;
        };
        const auto constants = [&](const auto& row) { return kept_in(space, data::outcomes::borrowed(row.constants, row.constant_count)).data(); };
        const auto function = [&](scheduling_function step) {
            step.name = named(step.name);
            step.constants = constants(step);
            return step;
        };
        const auto chained = [&](scheduling_chain chain) {
            chain.name = named(chain.name);
            chain.steps = stored(chain.steps, chain.step_count, function);
            chain.advance = named(chain.advance);
            return chain;
        };
        pass.function = named(pass.function);
        pass.linked = stored(pass.linked, pass.linked_count, named);
        pass.chain = single(pass.chain, chained);
        pass.constants = constants(pass);
        pass.arguments = kept_in(space, arguments).data();
        pass.draw = single(pass.draw, drawing);
        pass.counted = std::invoke(place, pass.counted);
        return pass;
    }

    static auto free_slots(std::span<const scheduling_argument> arguments, std::span<const Record> records) -> std::vector<std::uint32_t> {
        std::array<std::uint64_t, scheduling_stage_object + 1U> occupied{};
        const auto buffer = [](const scheduling_argument& argument) static { return argument.kind == scheduling_argument_kind_buffer; };
        std::ranges::for_each(arguments | std::views::filter(buffer), [&](const scheduling_argument& argument) { occupied[argument.stage] |= role_mask(argument.slot); });
        std::vector<std::uint32_t> slots{};
        slots.reserve(records.size());
        std::ranges::for_each(records, [&](const Record& record) {
            const auto used = std::ranges::fold_left(record.stages, std::uint64_t{}, [&](std::uint64_t held, scheduling_stage stage) { return held | occupied[stage]; });
            const auto slot = static_cast<std::uint32_t>(std::countr_one(used));
            std::ranges::for_each(record.stages, [&](scheduling_stage stage) { occupied[stage] |= role_mask(slot); });
            slots.push_back(slot);
        });
        return slots;
    }

    static constexpr auto present(const scheduling_resource& output) -> bool { return output.extent[0] != 0U || output.bytes != 0U; }

    // --- [BUILDING]

    auto available(std::uint32_t role, Resource made) [[clang::lifetimebound]] -> std::optional<scheduling_resource&> {
        const auto owned = made != Resource::none && wants(role) && !holds(role) ? data::outcomes::at(std::span{resources_}, std::to_underlying(made) - 1U) : std::nullopt;
        return owned && owned->source == scheduling_source_scratch ? owned : std::nullopt;
    }

    auto added(const scheduling_resource& content) -> Resource {
        resources_.push_back(content);
        return Resource{static_cast<std::uint32_t>(resources_.size())};
    }

    auto placed(const scheduling_resource& output) -> Placed {
        const bool reachable = output.source == scheduling_source_caller;
        const bool wanted = reachable && !holds(output.role) && wants(output.role);
        const auto written = wanted ? added(output) : scratch(output);
        return {.written = written, .read = reachable && holds(output.role) ? added(output) : written};
    }

    auto placed(std::span<const scheduling_resource> outputs) -> std::vector<Placed> {
        std::vector<Placed> places{};
        places.reserve(outputs.size());
        std::ranges::for_each(outputs, [&](const scheduling_resource& output) { places.push_back(present(output) ? placed(output) : Placed{}); });
        return places;
    }

    // --- [SELECTION]

    auto is_root(const scheduling_resource& resource) const -> bool {
        return (resource.source == scheduling_source_caller && !holds(resource.role) && wants(resource.role)) || (resource.source == scheduling_source_next && (finishes_ || wants(resource.role)));
    }

    auto selected() const -> Selection {
        std::vector<std::uint32_t> needed(resources_.size() + 1U);
        std::ranges::transform(resources_, std::next(needed.begin()), [this](const scheduling_resource& resource) { return is_root(resource) ? 1U : 0U; });
        std::vector<std::uint32_t> steps(steps_.size());
        std::ranges::for_each(std::views::indices(steps_.size()) | std::views::reverse, [&](std::size_t index) {
            auto references = references_of(steps_[index]);
            steps[index] = std::ranges::any_of(references, [&](const Reference& item) { return item.writes() && needed[item.resource] != 0U; });
            std::ranges::for_each(references, [&](const Reference& item) { needed[item.resource] |= steps[index]; });
        });
        std::ranges::for_each(groups_, [&](const Group& group) {
            const auto outputs = std::span{needed}.subspan(group.first + 1U, group.count);
            std::ranges::fill(outputs, std::ranges::max(outputs));
        });
        std::ranges::iota(needed | std::views::filter([](std::uint32_t used) static { return used != 0U; }), 1U);
        return {.steps = std::move(steps), .places = std::move(needed)};
    }

    // --- [WINDOWS]

    static constexpr auto counted_from_one(std::uint16_t texels) -> std::uint16_t { return static_cast<std::uint16_t>(texels + 1U); }

    static constexpr auto spacing(const scheduling_resource& resource, std::uint32_t level = 1U) -> std::uint32_t {
        return resource.step == stands_whole ? 1U : step_at(resource, std::max(level, 1U) - 1U);
    }

    static constexpr auto framed(const scheduling_resource& resource) -> bool {
        return (resource.kind == scheduling_resource_kind_plane || resource.kind == scheduling_resource_kind_planes) && resource.step != stands_whole;
    }

    auto reads_picture() const -> bool {
        const auto selection = selected();
        return prepares_picture(selection) || std::ranges::any_of(std::views::zip(resources_, selection.places | std::views::drop(1)), [this](const auto& row) {
            const auto& [resource, place] = row;
            return place != 0U && resource.source == scheduling_source_caller && !wants(resource.role) && framed(resource);
        });
    }

    auto prepares_picture(const Selection& selection) const -> bool {
        return std::ranges::any_of(groups_, [&](const Group& group) { return selection.places[group.first + 1U] != 0U && group.plan->reads_picture(); });
    }

    auto window(const Selection& selection) const -> Window {
        constexpr auto whole = std::numeric_limits<std::uint32_t>::max();
        const auto used = [&](std::size_t index) { return selection.places[index + 1U] != 0U; };
        const auto prepared = prepares_picture(selection) ? whole : 0U;
        const auto along = [&](std::size_t axis) {
            std::vector<std::uint32_t> margins(resources_.size() + 1U);
            auto beside = prepared;
            std::ranges::for_each(
                std::views::indices(steps_.size()) | std::views::reverse | std::views::filter([&](std::size_t index) { return selection.steps[index] != 0U; }), [&](std::size_t index) {
                    const auto& step = steps_[index];
                    const auto arguments = data::outcomes::borrowed(step.arguments, step.argument_count);
                    const bool placed = std::ranges::any_of(arguments, [axis](const scheduling_argument& argument) { return std::span{argument.reach}[axis] != 0U; });
                    auto outputs = references_of(step) | std::views::filter(&Reference::writes);
                    const auto decided = std::ranges::fold_left(outputs, step.counted != 0U && !placed ? whole : 0U, [&](std::uint32_t held, const Reference& item) {
                        return resources_[item.resource - 1U].step == stands_whole ? whole : std::max(held, margins[item.resource]);
                    });
                    const auto named = reached_[index].transform([&](const Reach& place) {
                        const auto texels = std::array{place.across, place.down}[axis];
                        return texels == std::numeric_limits<std::uint16_t>::max() || decided == whole ? whole : decided + texels;
                    });
                    beside = std::max(beside, named.value_or(0U));
                    std::ranges::for_each(arguments | std::views::filter([&](const scheduling_argument& argument) {
                        return argument.resource != 0U && argument.access == scheduling_access_read && resources_[argument.resource - 1U].step != stands_whole;
                    }),
                        [&](const scheduling_argument& argument) {
                            const auto texels = std::span{argument.reach}[axis];
                            const auto pixels = spacing(resources_[argument.resource - 1U], argument.level);
                            const auto wanted = std::uint64_t{decided} + (std::uint64_t{texels} - 1U) * pixels;
                            const auto rounded = std::min((wanted + pixels - 1U) / pixels * pixels, std::uint64_t{whole});
                            margins[argument.resource] = texels == 0U || decided == whole ? whole : std::max(margins[argument.resource], static_cast<std::uint32_t>(rounded));
                        });
                });
            const auto given = [](const auto& row) static { return std::get<0>(row).source != scheduling_source_prepared && framed(std::get<0>(row)); };
            const auto widest = std::ranges::fold_left(std::views::zip(resources_, margins | std::views::drop(1)) | std::views::filter(given) | std::views::values, beside, std::ranges::max);
            return widest == whole ? 0U : widest + 1U;
        };
        const auto aligned = std::ranges::fold_left(std::views::indices(resources_.size()) | std::views::filter(used), 1U, [&](std::uint32_t held, std::size_t index) {
            return std::lcm(held, spacing(resources_[index], resources_[index].levels));
        });
        const auto blocked = std::ranges::fold_left(std::views::indices(steps_.size()), aligned, [&](std::uint32_t held, std::size_t index) {
            auto references = references_of(steps_[index]);
            const auto written = std::ranges::find_last_if(references, &Reference::writes);
            const auto texel = written.empty() ? 1U : spacing(resources_[written.front().resource - 1U]);
            return selection.steps[index] != 0U ? std::lcm(held, std::max(steps_[index].block, 1U) * texel) : held;
        });
        return {.reach = {along(0U), along(1U)}, .step = blocked};
    }

    // --- [EARLIER]

    auto earlier(const Selection& selection) const -> std::uint32_t {
        const auto pairs = std::ranges::count(resources_, scheduling_source_previous, &scheduling_resource::source);
        const auto swept = [&](std::vector<std::uint32_t> pictures, auto) {
            std::ranges::for_each(
                std::views::indices(resources_.size()) | std::views::filter([&](std::size_t index) { return resources_[index].source == scheduling_source_previous; }), [&](std::size_t index) {
                    const auto stated = resources_[index].earlier;
                    pictures[index + 1U] = stated == hands_on ? 0U : stated != 0U ? stated : pictures[index] + 1U;
                });
            std::ranges::for_each(std::views::indices(steps_.size()) | std::views::filter([&](std::size_t index) { return selection.steps[index] != 0U; }), [&](std::size_t index) {
                auto references = references_of(steps_[index]);
                const auto decided = std::ranges::fold_left(
                    references, 0U, [&](std::uint32_t held, const Reference& item) { return item.access == scheduling_access_written ? held : std::max(held, pictures[item.resource]); });
                std::ranges::for_each(references | std::views::filter(&Reference::writes), [&](const Reference& item) {
                    const auto resource = item.resource;
                    const auto& content = resources_[resource - 1U];
                    const auto stated = content.source == scheduling_source_next ? content.earlier : 0U;
                    pictures[resource] = stated == hands_on ? 0U : stated != 0U ? stated - 1U : std::max(pictures[resource], decided);
                });
            });
            return pictures;
        };
        const auto rounds = std::views::iota(std::ptrdiff_t{0}, pairs + 1);
        const auto settled = std::ranges::fold_left(rounds, std::vector<std::uint32_t>(resources_.size() + 1U), swept);
        const auto after = std::ranges::fold_left(rounds, settled, swept);
        return std::ranges::fold_left(std::views::indices(resources_.size()), std::uint32_t{1U}, [&](std::uint32_t held, std::size_t index) {
            const auto& resource = resources_[index];
            const bool shown = (resource.source == scheduling_source_caller || resource.source == scheduling_source_next) && !holds(resource.role) && wants(resource.role);
            return !shown || held == 0U ? held : after[index + 1U] != settled[index + 1U] ? 0U : std::max(held, settled[index + 1U] + 1U);
        });
    }

    auto carried(const Selection& selection) const -> std::uint64_t {
        return std::ranges::fold_left(std::views::indices(resources_.size()), std::uint64_t{}, [&](std::uint64_t held, std::size_t index) {
            const auto& resource = resources_[index];
            return resource.source == scheduling_source_previous && resource.earlier == hands_on && selection.places[index + 1U] != 0U ? held | role_mask(resource.pair) : held;
        });
    }

    // --- [LAYOUT]

    static auto confined(scheduling_pass pass, const scheduling_region& region) -> scheduling_pass {
        std::ranges::copy(region.origin, std::begin(pass.origin));
        std::ranges::copy(region.extent, std::begin(pass.grid));
        return pass;
    }

    auto laid_out(auto& space, const Selection& selection) const -> scheduling_plan {
        const auto& places = selection.places;
        std::vector<const scheduling_plan* _Nullable> made(resources_.size());
        std::ranges::for_each(groups_ | std::views::filter([&](const Group& group) { return places[group.first + 1U] != 0U; }),
            [&](const Group& group) { std::ranges::fill(std::span{made}.subspan(group.first, group.count), kept_in(space, std::array{group.plan->written(space)}).data()); });
        std::vector<scheduling_resource> resources{};
        std::map<std::array<std::uint32_t, 3>, std::span<const scheduling_region>> storage{};
        std::ranges::for_each(regions_, [&](const auto& row) { storage.emplace(row.first, kept_in(space, row.second)); });
        std::ranges::for_each(std::views::indices(resources_.size()) | std::views::filter([&](std::size_t index) { return places[index + 1U] != 0U; }), [&](std::size_t index) {
            auto resource = resources_[index];
            const auto regions = regions_.find(std::to_array(resource.extent));
            const bool owned = resource.source == scheduling_source_next || resource.source == scheduling_source_scratch;
            const bool sparse = owned && resource.kind == scheduling_resource_kind_volume && regions != regions_.end();
            resource.made = made[index];
            resource.regions = sparse ? storage[regions->first].data() : nullptr;
            resource.region_count = sparse ? regions->second.size() : 0UZ;
            resources.push_back(resource);
        });
        std::vector<scheduling_pass> passes{};
        std::ranges::for_each(std::views::indices(steps_.size()) | std::views::filter([&](std::size_t index) { return selection.steps[index] != 0U; }), [&](std::size_t index) {
            const auto pass = copied(space, steps_[index], [&](std::uint32_t resource) { return places[resource]; });
            const auto found = regions_.find(std::to_array(pass.grid));
            const bool split = found != regions_.end() && pass.cut == scheduling_axis_flags_all && pass.unit == scheduling_unit_threads && pass.counted == 0U && pass.draw == nullptr
                               && std::ranges::all_of(pass.origin, [](std::uint32_t value) static { return value == 0U; })
                               && std::ranges::all_of(pass.group, [](std::uint32_t value) static { return value == 0U; });
            split && !found->second.empty() ? passes.append_range(found->second | std::views::transform(std::bind_front(confined, pass))) : passes.push_back(pass);
        });
        return {.resources = space.rows(resources).data(), .resource_count = resources.size(), .passes = space.rows(passes).data(), .pass_count = passes.size()};
    }

    auto written(Arena& arena) const -> scheduling_plan {
        const auto selection = selected();
        const auto [reach, spacing] = window(selection);
        auto plan = laid_out(arena, selection);
        plan.shape = digest(selection, false);
        std::ranges::copy(reach, std::begin(plan.reach));
        plan.step = spacing;
        plan.earlier = earlier(selection);
        plan.carried = carried(selection);
        return plan;
    }

    auto written(Hashed& held) const -> scheduling_plan { return laid_out(held, selected()); }

    auto digest(const Selection& selection, bool with_records) const -> std::uint64_t {
        Hashed held{.with_records = with_records};
        const auto plan = laid_out(held, selection);
        return held.digest.add(std::as_bytes(std::span{&plan, 1UZ})).value();
    }

    scheduling_request request_;
    bool finishes_;
    std::map<std::array<std::uint32_t, 3>, std::vector<scheduling_region>> regions_{};
    std::vector<scheduling_resource> resources_{};
    std::vector<Group> groups_{};
    std::vector<scheduling_pass> steps_{};
    std::vector<std::optional<Reach>> reached_{};
    Own own_{};
};

struct Field_view {
    field_chain_header header;
    std::span<const std::byte> bytes;

    auto size() const -> std::size_t { return std::max(bytes.size(), sizeof(header)) + header.pictures * sizeof(std::uint64_t); }

    auto fits(std::uint32_t first_role, Control_name control = "fields") const -> std::expected<void, scheduling_refusal> {
        const auto loaded = [&](std::size_t offset, auto value) {
            std::ranges::copy(bytes.subspan(offset, sizeof(value)), std::as_writable_bytes(std::span{&value, 1UZ}).begin());
            return value;
        };
        const auto step = [&](std::uint32_t offset) { return loaded(offset, field_step{}); };
        const auto follower = [&](std::uint32_t offset) { return loaded(offset, field_follower{}); };
        const bool empty = bytes.empty() && header.steps == 0U && header.pictures == 0U;
        return within(control, header.pictures, 0.0, std::saturating_sub(std::uint32_t{std::numeric_limits<std::uint64_t>::digits}, first_role)).and_then([&] {
            return within(control, empty || (header.bytes == bytes.size() && field_chain_fits(header, step, follower)), true, true);
        });
    }

    auto form() const -> scheduling_constant;

    auto handles(Plan& plan, std::uint32_t first_role, std::size_t record, std::size_t start = 0UZ) const -> std::vector<Handle> {
        const auto table = start + std::max(bytes.size(), sizeof(header));
        const auto bound = [&](std::uint32_t slot) {
            return Handle{.record = record, .offset = table + slot * sizeof(std::uint64_t), .texture = plan.supplied(first_role + slot, plane(scheduling_format_any, 0U, 0U))};
        };
        return std::views::indices(header.pictures) | std::views::transform(bound) | std::ranges::to<std::vector>();
    }

    auto reads(Plan& plan, std::uint32_t first_role, Reads reads = {}, const auto&... following) const -> Reads {
        reads.handles.append_range(handles(plan, first_role, reads.records.size()));
        reads.records.emplace_back(*this);
        (reads.records.emplace_back(following), ...);
        reads.constants.append_range(std::array{form(), kinds()});
        return reads;
    }

    auto kinds() const -> scheduling_constant;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONTENT]

inline constexpr auto spelled = [](const char* _Nullable text) static { return std::string{data::outcomes::text_of(text)}; };

template <std::invocable<std::size_t, std::size_t, std::size_t, std::size_t, std::size_t> Write>
auto tile_rows(std::span<const scheduling_region> boxes, std::array<std::size_t, 3> tile, Write write) -> std::size_t {
    const auto cover = [&] {
        std::vector<std::array<std::size_t, 4>> rows;
        const auto filled = [](const scheduling_region& box) static { return !std::ranges::contains(box.extent, 0U); };
        std::ranges::for_each(boxes | std::views::filter(filled), [&](const scheduling_region& region) {
            const auto along = [&](std::size_t axis) {
                const auto first = std::size_t{std::span{region.origin}[axis]};
                const auto last = first + std::span{region.extent}[axis] - 1U;
                return std::views::iota(first / tile[axis], last / tile[axis] + 1U);
            };
            const auto across = along(0U);
            std::ranges::for_each(
                along(2U), [&](std::size_t z) { rows.append_range(along(1U) | std::views::transform([&](std::size_t y) { return std::array{z, y, across.front(), across.back() + 1U}; })); });
        });
        std::ranges::sort(rows);
        std::optional<std::size_t> offset{0UZ};
        const auto emit = [&](const auto& row) {
            const auto& [z, y, x, end] = row;
            const auto width = end - x;
            const auto advance = [&](std::size_t before) {
                std::invoke(write, x, y, z, width, before);
                return before + width;
            };
            offset = offset && width <= std::numeric_limits<std::size_t>::max() - *offset ? offset.transform(advance) : std::nullopt;
        };
        const auto merged = std::ranges::fold_left_first(rows, [&](auto held, const auto& row) {
            const bool joins = held[0] == row[0] && held[1] == row[1] && row[2] <= held[3];
            const auto separate = [&] {
                emit(held);
                return row;
            };
            return joins ? std::array{held[0], held[1], held[2], std::max(held[3], row[3])} : separate();
        });
        std::ranges::for_each(merged, emit);
        return offset.value_or(0UZ);
    };
    return std::ranges::contains(tile, 0UZ) ? 0UZ : cover();
}

struct Preparation {
    const scheduling_plan* _Nullable child;
    std::vector<std::size_t> places{};
};

inline auto preparations_of(std::span<const scheduling_resource> resources) -> std::vector<Preparation> {
    std::map<const scheduling_plan* _Nullable, std::size_t> positions;
    std::vector<Preparation> groups;
    const auto prepared = [&](std::size_t place) { return resources[place].source == scheduling_source_prepared; };
    std::ranges::for_each(std::views::indices(resources.size()) | std::views::filter(prepared), [&](std::size_t place) {
        const auto* const child = resources[place].made;
        const auto [position, first] = positions.try_emplace(child, groups.size());
        auto& group = first ? groups.emplace_back(Preparation{.child = child}) : groups[position->second];
        group.places.push_back(place);
    });
    return groups;
}

constexpr auto planes(scheduling_format format, std::uint32_t width, std::uint32_t height, std::uint32_t count) -> scheduling_resource {
    return {.kind = scheduling_resource_kind_planes, .format = format, .extent = {width, height, count}};
}

constexpr auto standing_whole(scheduling_resource content) -> scheduling_resource {
    content.step = stands_whole;
    return content;
}

template <typename Row = std::byte>
constexpr auto buffer(std::uint64_t count = 1U, bool zeroed = false) -> scheduling_resource {
    return {.kind = scheduling_resource_kind_buffer, .bytes = std::saturating_mul(count, std::uint64_t{sizeof(Row)}), .zeroed = zeroed ? 1U : 0U};
}

constexpr auto forgetting(scheduling_resource content, double pictures) -> scheduling_resource {
    constexpr auto farthest = 1.0e6;
    content.earlier = pictures < farthest ? 1U + static_cast<std::uint32_t>(std::ceil(std::max(pictures, 0.0))) : 0U;
    return content;
}

constexpr auto handing_on(scheduling_resource content) -> scheduling_resource {
    content.earlier = hands_on;
    return content;
}

inline auto until_faded(double share, double bits) -> double { return share < 1.0 ? bits / -std::log2(share) : std::numeric_limits<double>::infinity(); }

constexpr auto any_size(scheduling_resource content) -> scheduling_resource {
    std::ranges::fill(content.extent, 0U);
    return content;
}

constexpr auto halved(scheduling_resource content, std::uint32_t times = 1U) -> scheduling_resource {
    const auto reduced = [times](std::uint32_t value) { return value == 0U ? 0U : times >= std::numeric_limits<std::uint32_t>::digits ? 1U : 1U + ((value - 1U) >> times); };
    content.extent[0] = reduced(content.extent[0]);
    content.extent[1] = reduced(content.extent[1]);
    content.step = step_at(content, times);
    return content;
}

auto listed(std::ranges::forward_range auto&& rows, const auto& absent) -> Record { return std::ranges::empty(rows) ? Record{absent} : Record{std::forward<decltype(rows)>(rows)}; }

// --- [ARGUMENTS]

constexpr auto texture(std::uint32_t slot, Resource held, scheduling_access access = scheduling_access_read, std::uint32_t level = 0U) -> scheduling_argument {
    return {.kind = scheduling_argument_kind_texture, .slot = slot, .resource = std::to_underlying(held), .access = access, .level = level};
}

constexpr auto storage(std::uint32_t slot, Resource held, scheduling_access access = scheduling_access_read, std::uint64_t offset = 0U) -> scheduling_argument {
    return {.kind = scheduling_argument_kind_buffer, .slot = slot, .resource = std::to_underlying(held), .access = access, .offset = offset};
}

constexpr auto memory(std::uint32_t slot, std::uint64_t bytes) -> scheduling_argument {
    constexpr auto alignment = 16U;
    return {.kind = scheduling_argument_kind_memory, .slot = slot, .size = (bytes + alignment - 1U) / alignment * alignment};
}

template <typename Value>
    requires std::unsigned_integral<Value> || std::is_enum_v<Value>
constexpr auto constant(std::uint32_t index, Value value) -> scheduling_constant {
    return {.index = index, .value = static_cast<std::uint32_t>(value), .type = std::same_as<Value, bool> ? scheduling_constant_type_bool : scheduling_constant_type_uint};
}

auto texels(std::floating_point auto length) -> std::uint16_t {
    constexpr auto widest = std::numeric_limits<std::uint16_t>::max() - 1;
    return static_cast<std::uint16_t>(std::fmin(std::ceil(length), decltype(length){widest}));
}

constexpr auto around(std::uint16_t side) -> Reach { return {.across = side, .down = side}; }

inline constexpr auto everywhere = around(std::numeric_limits<std::uint16_t>::max());

// --- [FIELDS]

inline auto Field_view::form() const -> scheduling_constant { return constant(field_form_constant, header.steps == 0U ? field_chain_form_none : header.form); }

inline auto Field_view::kinds() const -> scheduling_constant {
    struct Steps {
        std::span<const std::byte> rest;
        std::uint32_t mask{};
    };

    const auto advance = [](Steps held, std::uint32_t) static {
        field_step step{};
        std::ranges::copy(held.rest.first(std::min(held.rest.size(), sizeof(step))), std::as_writable_bytes(std::span{&step, 1UZ}).begin());
        return Steps{.rest = held.rest.subspan(std::min<std::size_t>(held.rest.size(), step.stride)), .mask = held.mask | field_kind_bit(step.type)};
    };
    const auto records = bytes.subspan(std::min(bytes.size(), sizeof(header)));
    const auto steps = std::views::indices(std::min(header.steps, std::uint32_t{field_steps_limit}));
    return constant(field_kinds_constant, std::ranges::fold_left(steps, Steps{.rest = records}, advance).mask);
}

inline constexpr auto fields_of = [](const void* _Nullable fields [[clang::lifetimebound]]) static {
    const auto* const first = static_cast<const std::byte*>(fields);
    field_chain_header header{};
    std::ranges::copy(data::outcomes::borrowed(first, sizeof(header)), std::as_writable_bytes(std::span{&header, 1UZ}).begin());
    return Field_view{.header = header, .bytes = data::outcomes::borrowed(first, header.bytes)};
};

inline auto Record::append(const Field_view& fields) -> void {
    const auto start = bytes.size();
    bytes.resize(start + fields.size());
    std::ranges::copy(fields.bytes, std::span{bytes}.subspan(start).begin());
}

// --- [REFUSALS]

inline auto sized(const scheduling_request& request, double most = shading_grid_longest_side) -> std::expected<void, scheduling_refusal> {
    return every(within("width", request.width, 1.0, most), within("height", request.height, 1.0, most));
}

inline auto sized(packed_float2 extent, packed_float2 texel) -> std::expected<void, scheduling_refusal> {
    return every(within("texel.x", texel.x, 0x1p-10, 0x1p10), within("texel.y", texel.y, 0x1p-10, 0x1p10)).and_then([&] {
        return every(within("width", std::ceil(double{extent.x} / double{texel.x}), 1.0, shading_grid_longest_side),
            within("height", std::ceil(double{extent.y} / double{texel.y}), 1.0, shading_grid_longest_side));
    });
}

inline auto supplies(const scheduling_request& request, std::uint32_t role, Control_name control, bool needed = true, std::uint32_t row = 0U) -> std::expected<void, scheduling_refusal> {
    return within(control, includes(request.held, role) ? 1.0 : 0.0, needed ? 1.0 : 0.0, 1.0, row);
}

constexpr auto whole_of(const auto& shown, const scheduling_request& request) -> shading_kernel_origin {
    return shown.whole.x > 0U && shown.whole.y > 0U ? shown.whole : shading_kernel_origin{.x = request.width, .y = request.height};
}

auto inside_whole(const auto& shown, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto whole = whole_of(shown, request);
    return every(within("origin.x", shown.origin.x, 0.0, static_cast<double>(whole.x) - request.width), within("origin.y", shown.origin.y, 0.0, static_cast<double>(whole.y) - request.height));
}

template <auto Planner>
inline constexpr scheduling_planner planner_of = []<typename Settings>(std::size_t (*)(const Settings* _Nonnull, SCHEDULING_OUTPUT)) static -> scheduling_planner {
    return [](const void* settings, SCHEDULING_OUTPUT) static { return Planner(static_cast<const Settings*>(settings), request, storage, size, refusal); };
}(Planner);

inline auto answered(const std::expected<void, scheduling_refusal>& found, std::optional<scheduling_refusal&> refusal) noexcept -> bool {
    return found
        .transform_error([&](const scheduling_refusal& reason) {
            std::ranges::fill(refusal, reason);
            return reason;
        })
        .has_value();
}

auto answered(packed_float2 extent, packed_float2 texel, scheduling_refusal* _Nullable refusal, std::invocable auto check) noexcept -> bool {
    return answered(sized(extent, texel).and_then(std::move(check)), data::outcomes::borrowed(refusal));
}

template <std::invocable Operation>
    requires Written_result<std::invoke_result_t<Operation>>
auto stated(Operation operation, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept -> std::size_t {
    const auto refused = [refusal](const scheduling_refusal& reason) {
        std::ranges::fill(data::outcomes::borrowed(refusal, 1UZ), reason);
        return 0UZ;
    };
    try {
        const auto made = std::invoke(std::move(operation));
        const auto bytes = made ? made->write(data::outcomes::borrowed(static_cast<std::byte*>(storage), size)) : 0UZ;
        return bytes != 0U ? bytes : refused(made ? scheduling_refusal{} : made.error());
    } catch (const std::exception&) {
        return refused({});
    }
}

#define SCHEDULING_PLAN(name, type, input) \
    extern "C" auto name##_plan(const type* _Nonnull(input), SCHEDULING_OUTPUT) noexcept -> std::size_t { \
        return graphics::scheduling::stated([&] { return planned(*(input), *request); }, storage, size, refusal); \
    }

}

#pragma clang assume_nonnull end
