#include "slot_map_fuzzer.hpp"

#include <fuzzer/FuzzedDataProvider.h>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <compare>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <format>
#include <functional>
#include <limits>
#include <memory>
#include <memory_resource>
#include <new>
#include <optional>
#include <ranges>
#include <source_location>
#include <span>
#include <string>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/errors.hpp"
#include "rhino/slot_map.hpp"

namespace rhino::values {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Command : std::uint8_t { accept, decline, remove, take, throwing, nested, refused_outer, throwing_outer, release_peer, emplace, accept_zero };

struct Handle {
    std::uint8_t index{};
    std::uint8_t generation{};
    std::uint8_t pool{};

    constexpr auto operator<=>(const Handle&) const noexcept -> std::strong_ordering = default;
};

struct Violation {
    std::source_location location;
    Handle key;
};

template <std::invocable Work>
auto contain(Work work) -> std::invoke_result_t<Work> try {
    return std::invoke(std::move(work));
} catch (const std::bad_alloc&) {
    return std::unexpected{Rhino_error::out_of_memory};
}

struct Model;

struct Resource {
    std::reference_wrapper<Model> model;
    std::shared_ptr<std::byte> owner;
    std::optional<Handle> key;

    explicit Resource(Model& state [[clang::lifetimebound]]);
    ~Resource();
    Resource(Resource&& source) noexcept;
    auto operator=(Resource&&) -> Resource& = delete;

    auto bind(Handle handle) -> void;
};

struct Model {
    static constexpr std::uint8_t pool{7U};

    std::flat_map<Handle, std::weak_ptr<std::byte>>& issued;
    std::optional<Violation>& failed;
    std::flat_map<Handle, const Resource*> live{};
    std::array<unsigned, std::size_t{std::numeric_limits<std::uint8_t>::max()} + 1UZ> attempts{};
    std::size_t available{attempts.size()};
    std::optional<Handle> peer{};
    bool closing{};
    Slot_map<Resource, Handle> slots{pool};

    auto check(bool holds, Handle key, std::source_location location = std::source_location::current()) const noexcept -> const std::optional<Violation>& {
        failed = failed.or_else([&] noexcept { return holds ? std::nullopt : std::optional{Violation{.location = location, .key = key}}; });
        return failed;
    }

    auto candidates(Handle key) const {
        const auto past = issued.empty() ? std::uint8_t{} : static_cast<std::uint8_t>(issued.keys().back().index + 1U);
        constexpr auto foreign = static_cast<std::uint8_t>(pool ^ 1U);
        return std::array{
            key,
            Handle{.index = key.index, .generation = key.generation, .pool = foreign},
            Handle{.index = key.index, .generation = static_cast<std::uint8_t>(key.generation + 1U), .pool = key.pool},
            Handle{.index = key.index, .generation = static_cast<std::uint8_t>(key.generation - 1U), .pool = key.pool},
            Handle{.index = past, .generation = key.generation, .pool = key.pool},
            Handle{.index = past, .generation = key.generation, .pool = foreign},
            Handle{}
        };
    }

    auto hidden(Handle key) const noexcept -> void {
        check(slots.find(key) == std::unexpected{Rhino_error::missing}, key);
        check(slots.find({.index = key.index, .pool = key.pool}) == std::unexpected{Rhino_error::missing}, key);
        check(!std::ranges::contains(slots.entries() | std::views::keys, key.index, &Handle::index), key);
    }

    auto counts(Handle key) const noexcept -> void {
        check(slots.size() == live.size(), key);
        check(slots.empty() == live.empty(), key);
    }

    auto owns(Handle key, const Resource& resource) const noexcept -> bool {
        const auto record = issued.find(key);
        return record != issued.end() && resource.key == key && resource.owner.use_count() == 1 && resource.owner == record->second.lock();
    }

    auto inspect() const -> std::optional<Violation> {
        counts({});
        std::ranges::for_each(issued, [&](const auto& record) {
            const auto& [key, lifetime] = record;
            check(lifetime.use_count() == static_cast<long>(live.contains(key)), key);
            std::ranges::for_each(candidates(key), [&](auto candidate) {
                const auto expected = live.find(candidate);
                const auto found = slots.find(candidate);
                const auto failure = candidate.pool == pool ? Rhino_error::missing : Rhino_error::mismatched;
                check(expected == live.end() ? found == std::unexpected{failure} : found && std::addressof(found->get()) == expected->second, candidate);
            });
        });
        const auto matches = [this](const auto& entry, const auto& expected) {
            const auto& [key, resource] = entry;
            return key == expected.first && std::addressof(resource) == expected.second && owns(key, resource);
        };
        return check(std::ranges::equal(slots.entries(), live, matches), {});
    }

    auto retire(Command command, Handle key) -> const std::optional<Violation>& {
        const auto failure = key.pool == pool ? Rhino_error::missing : Rhino_error::mismatched;
        const bool held = live.erase(key) != 0UZ;
        const auto transfer = [&](const Resource& taken) noexcept {
            check(held && owns(key, taken), key);
            counts(key);
            hidden(key);
        };
        const auto result = command == Command::take ? slots.take(key).transform(transfer) : slots.remove(key);
        available += static_cast<std::size_t>(held && key.generation < std::numeric_limits<std::uint8_t>::max());
        return check(held ? result.has_value() : result == std::unexpected{failure}, key);
    }

    auto publish(Handle key, const Resource& resource) -> void {
        check(owns(key, resource), key);
        check(live.emplace(key, std::addressof(resource)).second, key);
    }

    auto issue(std::expected<void, Rhino_error> decision = {}, std::size_t nested = 0UZ) -> const std::optional<Violation>& {
        const auto room = available;
        std::optional<Handle> reserved;
        const auto factory = [&](auto&& key) -> std::expected<Resource, Rhino_error> {
            check(room != 0UZ && !reserved, key);
            counts(key);
            reserved = key;
            Resource resource{*this};
            resource.bind(key);
            hidden(key);
            check(slots.take(key) == std::unexpected{Rhino_error::missing}, key);
            check(slots.remove(key) == std::unexpected{Rhino_error::missing}, key);
            key = {};
            std::ranges::for_each(std::views::indices(nested), [&](std::size_t) {
                const auto first = live.empty() ? std::nullopt : std::optional{live.keys().front()};
                std::ranges::for_each(first, [this](auto held) { retire(Command::take, held); });
                issue();
            });
            const bool exhausted = decision == std::unexpected{Rhino_error::out_of_memory};
            const std::pmr::vector<std::byte> claimed(1UZ, exhausted ? std::pmr::null_memory_resource() : std::pmr::new_delete_resource());
            return decision.transform([&resource] { return std::move(resource); });
        };
        const auto result = contain([&] { return slots.add(factory); });
        const auto key = reserved.value_or(Handle{});
        check(reserved.has_value() == (room != 0UZ), key);
        available += static_cast<std::size_t>(reserved && !decision && key.generation < std::numeric_limits<std::uint8_t>::max());
        const auto stored = result.and_then([&](auto issued_key) { return slots.find(issued_key).transform([&](const Resource& resource) { publish(issued_key, resource); }); });
        const auto expected = reserved ? decision.transform([key] { return key; }) : std::unexpected{Rhino_error::out_of_range};
        return check(result == expected && stored.has_value() == result.has_value(), key);
    }

    auto place(std::expected<Handle, Rhino_error> result) -> std::optional<Violation> {
        const auto room = available;
        const auto stored = result.and_then([&](auto key) {
            return slots.find(key).transform([&](Resource& resource) {
                resource.bind(key);
                publish(key, resource);
            });
        });
        return check(room != 0UZ ? stored.has_value() : result == std::unexpected{Rhino_error::out_of_range}, result.value_or(Handle{}));
    }

    auto release_peer() -> std::optional<Violation> {
        std::ranges::for_each(std::views::indices(std::min(available, 2UZ)), [this](std::size_t) { issue(); });
        const auto pair = live.size() >= 2UZ ? std::optional{std::pair{live.keys().front(), live.keys().back()}} : std::nullopt;
        std::ranges::for_each(pair, [this](const auto& ends) {
            peer = ends.second;
            retire(Command::remove, ends.first);
            check(!peer, {});
        });
        return failed;
    }

    auto apply(FuzzedDataProvider& input) -> std::optional<Violation> {
        const auto command = input.PickValueInArray(magic_enum::enum_values<Command>());
        switch (command) {
        case Command::remove:
        case Command::take: {
            const auto key = issued.empty() ? Handle{.generation = 1U, .pool = pool} : issued.keys()[input.ConsumeIntegralInRange(0UZ, issued.size() - 1UZ)];
            return retire(command, input.PickValueInArray(candidates(key)));
        }
        case Command::release_peer:
            return release_peer();
        case Command::accept:
            return issue();
        case Command::nested:
            return issue({}, 1UZ);
        case Command::decline:
            return issue(std::unexpected{Rhino_error::declined});
        case Command::refused_outer:
            return issue(std::unexpected{Rhino_error::declined}, 1UZ);
        case Command::throwing:
            return issue(std::unexpected{Rhino_error::out_of_memory});
        case Command::throwing_outer:
            return issue(std::unexpected{Rhino_error::out_of_memory}, 1UZ);
        case Command::emplace:
            return place(slots.emplace(*this));
        case Command::accept_zero:
            return place(slots.add([this] {
                check(available != 0UZ, {});
                return Resource{*this};
            }));
        }
    }
};

Resource::Resource(Model& state)
    : model{state}, owner{std::make_shared<std::byte>()} {
    model.get().counts({});
}

Resource::Resource(Resource&& source) noexcept
    : model{source.model}, owner{std::move(source.owner)}, key{source.key} {
    std::ranges::for_each(key, std::bind_front<&Model::hidden>(model));
}

Resource::~Resource() {
    std::ranges::for_each(key, std::bind_front<&Model::hidden>(model));
    auto& state = model.get();
    state.check(!state.closing || (state.slots.empty() && state.slots.emplace(state) == std::unexpected{Rhino_error::out_of_range}), key.value_or(Handle{}));
    const auto peer = owner ? std::exchange(state.peer, std::nullopt) : std::nullopt;
    std::ranges::for_each(peer, [&](auto target) {
        state.check(key && state.slots.remove(*key) == std::unexpected{Rhino_error::missing}, target);
        state.retire(Command::remove, target);
        state.issue();
    });
}

auto Resource::bind(Handle handle) -> void {
    auto& state = model.get();
    state.check(state.available != 0UZ && !std::ranges::contains(state.live.keys(), handle.index, &Handle::index), handle);
    --state.available;
    const auto generation = ++state.attempts[handle.index];
    state.check(handle.pool == Model::pool && handle.generation == generation, handle);
    state.check(generation != 1U || handle.index + 1UZ == state.attempts.size() - state.available, handle);
    key = handle;
    state.check(state.issued.emplace(handle, owner).second, handle);
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto violation(std::span<const std::uint8_t> bytes) -> std::optional<std::string> {
    FuzzedDataProvider input{bytes.data(), bytes.size()};
    std::flat_map<Handle, std::weak_ptr<std::byte>> issued;
    std::optional<Violation> failed;
    std::optional<std::size_t> refused;
    {
        Model model{.issued = issued, .failed = failed};
        const auto steps = std::views::iota(0UZ) | std::views::take_while([&](std::size_t) { return !refused && input.remaining_bytes() != 0UZ; });
        std::ranges::for_each(steps, [&](std::size_t step) { refused = model.apply(input) || model.inspect() ? std::optional{step} : std::nullopt; });
        model.closing = true;
    }
    return failed
        .transform([&](const Violation& hit) {
            const auto when = refused ? std::format("step {}", *refused) : std::string{"at teardown"};
            return std::format("{}:{} {} key {}:{}:{}", hit.location.function_name(), hit.location.line(), when, hit.key.pool, hit.key.index, hit.key.generation);
        })
        .or_else([&] {
            const auto leaked = std::ranges::find_if(issued, [](const auto& record) static noexcept { return !record.second.expired(); });
            return leaked == issued.end() ? std::nullopt : std::optional{std::format("teardown leaked key {}:{}:{}", leaked->first.pool, leaked->first.index, leaked->first.generation)};
        });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t* bytes, std::size_t length);

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t* bytes, std::size_t length) {
    const auto fail = [] static -> int { __builtin_verbose_trap("slot map", "the map and its model disagree"); };
    return rhino::values::violation(std::views::counted(bytes, static_cast<std::ptrdiff_t>(length))) ? fail() : 0;
}
