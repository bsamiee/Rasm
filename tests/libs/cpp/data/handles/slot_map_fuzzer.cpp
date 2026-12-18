#include "slot_map_fuzzer.hpp"

#include <fuzzer/FuzzedDataProvider.h>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <expected>
#include <format>
#include <functional>
#include <iterator>
#include <limits>
#include <map>
#include <memory>
#include <new>
#include <optional>
#include <print>
#include <ranges>
#include <source_location>
#include <span>
#include <string>
#include <type_traits>
#include <utility>

#include "data/handles/slot_map.hpp"

namespace {

using data::handles::Handle;
using data::handles::Slot_map;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Command : std::uint8_t { accept, decline, remove, take, throwing, nested, refused_outer, throwing_outer, release_peer, emplace, accept_zero };

enum class Outcome : std::uint8_t { accept, decline, fail };

// --- [ERRORS] --------------------------------------------------------------------------

enum class Failure : std::uint8_t { declined, thrown, missing, out_of_range, mismatched };

struct Violation {
    std::source_location location;
    Handle<std::uint8_t> key;
};

template <std::invocable Work>
auto contain(Work work) -> std::invoke_result_t<Work> try {
    return std::invoke(work);
} catch (const std::bad_alloc&) {
    return std::unexpected{Failure::thrown};
}

// --- [MODELS] --------------------------------------------------------------------------

struct Model;

struct Resource {
    std::reference_wrapper<Model> model;
    std::shared_ptr<Handle<std::uint8_t>> owner;
    std::optional<Handle<std::uint8_t>> key;

    explicit Resource(Model& state [[clang::lifetimebound]]);
    Resource(Model& state [[clang::lifetimebound]], Handle<std::uint8_t> handle);
    ~Resource();
    Resource(Resource&& source) noexcept;
    auto operator=(Resource&&) -> Resource& = delete;

    auto bind(Handle<std::uint8_t> handle) -> void;
};

struct Model {
    static constexpr std::uint8_t pool{7U};

    std::map<Handle<std::uint8_t>, std::weak_ptr<Handle<std::uint8_t>>>& issued;
    std::optional<Violation>& failed;
    std::map<Handle<std::uint8_t>, const Resource*> live{};
    std::array<unsigned, std::size_t{std::numeric_limits<std::uint8_t>::max()} + 1UZ> attempts{};
    std::size_t available{attempts.size()};
    std::optional<Handle<std::uint8_t>> peer{};
    Slot_map<Resource, Handle<std::uint8_t>, Failure> slots{pool};

    auto check(bool holds, Handle<std::uint8_t> key, std::source_location location = std::source_location::current()) const noexcept -> const std::optional<Violation>& {
        failed = failed.or_else([&] noexcept { return holds ? std::nullopt : std::optional{Violation{.location = location, .key = key}}; });
        return failed;
    }

    auto candidates(Handle<std::uint8_t> key) const {
        const auto past = issued.empty() ? std::uint8_t{} : static_cast<std::uint8_t>(issued.rbegin()->first.index + 1U);
        constexpr auto foreign = static_cast<std::uint8_t>(pool ^ 1U);
        return std::array{
            key,
            Handle<std::uint8_t>{.index = key.index, .generation = key.generation, .pool = foreign},
            Handle<std::uint8_t>{.index = key.index, .generation = static_cast<std::uint8_t>(key.generation + 1U), .pool = key.pool},
            Handle<std::uint8_t>{.index = key.index, .generation = static_cast<std::uint8_t>(key.generation - 1U), .pool = key.pool},
            Handle<std::uint8_t>{.index = past, .generation = key.generation, .pool = key.pool},
            Handle<std::uint8_t>{.index = past, .generation = key.generation, .pool = foreign},
            Handle<std::uint8_t>{}
        };
    }

    auto hidden(Handle<std::uint8_t> key) const noexcept -> void {
        check(slots.find(key) == std::unexpected{Failure::missing}, key);
        check(slots.find({.index = key.index, .pool = key.pool}) == std::unexpected{Failure::missing}, key);
        check(std::ranges::none_of(slots.entries() | std::views::keys, [key](auto listed) noexcept { return listed.index == key.index; }), key);
    }

    auto owns(Handle<std::uint8_t> key, const Resource& resource) const noexcept -> bool {
        const auto record = issued.find(key);
        return record != issued.end() && resource.key == key && resource.owner.use_count() == 1 && resource.owner == record->second.lock();
    }

    auto inspect() const -> const std::optional<Violation>& {
        check(slots.size() == live.size(), {});
        check(slots.empty() == live.empty(), {});
        std::ranges::for_each(issued, [&](const auto& record) {
            const auto& [key, lifetime] = record;
            check(lifetime.use_count() == static_cast<long>(live.contains(key)), key);
            std::ranges::for_each(candidates(key), [&](auto candidate) {
                const auto expected = live.find(candidate);
                const auto found = slots.find(candidate);
                const auto failure = candidate.pool == pool ? Failure::missing : Failure::mismatched;
                check(expected == live.end() ? found == std::unexpected{failure} : found && std::addressof(found->get()) == expected->second, candidate);
            });
        });
        return check(std::ranges::equal(slots.entries(),
                         live,
                         [&](const auto& entry, const auto& expected) {
                             const auto& [key, resource] = entry;
                             return key == expected.first && std::addressof(resource) == expected.second && owns(key, resource);
                         }),
            {});
    }

    auto retire(Command command, Handle<std::uint8_t> key) -> const std::optional<Violation>& {
        const auto failure = key.pool == pool ? Failure::missing : Failure::mismatched;
        const auto record = live.extract(key);
        available += static_cast<std::size_t>(!record.empty() && key.generation < std::numeric_limits<std::uint8_t>::max());
        const auto transfer = [&](const Resource& taken) noexcept {
            check(!record.empty() && owns(key, taken), key);
            check(slots.size() == live.size() && slots.empty() == live.empty(), key);
            hidden(key);
        };
        const auto result = command == Command::take ? slots.take(key).transform(transfer) : slots.remove(key);
        return check(record.empty() ? result == std::unexpected{failure} : result.has_value(), key);
    }

    auto issue(Outcome outcome, std::size_t nested) -> const std::optional<Violation>& {
        const auto room = available;
        std::optional<Handle<std::uint8_t>> reserved;
        const auto factory = [&](auto&& key) -> std::expected<Resource, Failure> {
            check(room != 0UZ && !reserved, key);
            check(slots.size() == live.size() && slots.empty() == live.empty(), key);
            check(std::ranges::none_of(live | std::views::keys, [key](auto held) noexcept { return held.index == key.index; }), key);
            reserved = key;
            --available;
            Resource resource{*this, key};
            hidden(key);
            check(slots.take(key) == std::unexpected{Failure::missing}, key);
            check(slots.remove(key) == std::unexpected{Failure::missing}, key);
            key = {};
            std::ranges::for_each(std::views::indices(nested), [&](std::size_t) {
                const auto oldest = live.empty() ? std::nullopt : std::optional{live.begin()->first};
                std::ranges::for_each(oldest, [this](Handle<std::uint8_t> held) { retire(Command::take, held); });
                issue(Outcome::accept, 0UZ);
            });
            switch (outcome) {
            case Outcome::accept:
                return resource;
            case Outcome::decline:
                return std::unexpected{Failure::declined};
            case Outcome::fail:
                return std::invoke([] [[noreturn]] -> std::expected<Resource, Failure> { throw std::bad_alloc{}; });
            }
        };
        const auto result = contain([&] { return slots.add(factory); });
        const auto key = reserved.value_or(Handle<std::uint8_t>{});
        check(reserved.has_value() == (room != 0UZ), key);
        const bool accepted = outcome == Outcome::accept;
        const auto refusal = outcome == Outcome::fail ? Failure::thrown : Failure::declined;
        available += static_cast<std::size_t>(reserved && !accepted && key.generation < std::numeric_limits<std::uint8_t>::max());
        const auto published = result.transform([&](Handle<std::uint8_t> issued_key) {
            const auto found = slots.find(issued_key);
            check(found && owns(issued_key, found->get()), issued_key);
            check(found && live.emplace(issued_key, std::addressof(found->get())).second, issued_key);
            return issued_key;
        });
        return check(!reserved ? published == std::unexpected{Failure::out_of_range} : accepted ? published == key : published == std::unexpected{refusal}, key);
    }

    template <std::invocable Insert>
    auto place(Insert&& insert) -> const std::optional<Violation>& {
        const auto room = available;
        const auto result = std::invoke(std::forward<Insert>(insert));
        const auto published = result.transform([&](Handle<std::uint8_t> key) {
            check(room != 0UZ, key);
            check(std::ranges::none_of(live | std::views::keys, [key](auto held) noexcept { return held.index == key.index; }), key);
            --available;
            const auto found = slots.find(key);
            check(found.has_value(), key);
            const auto bound = found.transform([&](Resource& resource) {
                resource.bind(key);
                check(owns(key, resource), key);
                check(live.emplace(key, std::addressof(resource)).second, key);
            });
            check(bound.has_value(), key);
            return key;
        });
        return check(room != 0UZ ? published.has_value() : published == std::unexpected{Failure::out_of_range}, published.value_or(Handle<std::uint8_t>{}));
    }

    auto release_peer() -> const std::optional<Violation>& {
        std::ranges::for_each(std::views::indices(std::min(available, 2UZ)), [&](std::size_t) { issue(Outcome::accept, 0UZ); });
        std::ranges::for_each(std::views::indices(static_cast<std::size_t>(live.size() >= 2UZ)), [&](std::size_t) {
            peer = live.rbegin()->first;
            retire(Command::remove, live.begin()->first);
            check(!peer, {});
        });
        return failed;
    }

    auto apply(Command command, FuzzedDataProvider& input) -> std::optional<Violation> {
        switch (command) {
        case Command::remove:
        case Command::take:
            return retire(command,
                input.PickValueInArray(
                    candidates(issued.empty() ? Handle<std::uint8_t>{.generation = 1U, .pool = pool}
                                              : std::next(issued.begin(), static_cast<std::ptrdiff_t>(input.ConsumeIntegralInRange<std::size_t>(0UZ, issued.size() - 1UZ)))->first)));
        case Command::release_peer:
            return release_peer();
        case Command::accept:
            return issue(Outcome::accept, 0UZ);
        case Command::nested:
            return issue(Outcome::accept, 1UZ);
        case Command::decline:
            return issue(Outcome::decline, 0UZ);
        case Command::refused_outer:
            return issue(Outcome::decline, 1UZ);
        case Command::throwing:
            return issue(Outcome::fail, 0UZ);
        case Command::throwing_outer:
            return issue(Outcome::fail, 1UZ);
        case Command::emplace:
            return place([this] { return slots.emplace(*this); });
        case Command::accept_zero:
            return place([this] {
                return slots.add([this] {
                    check(available != 0UZ, {});
                    return Resource{*this};
                });
            });
        }
    }
};

Resource::Resource(Model& state)
    : model{state}, owner{std::make_shared<Handle<std::uint8_t>>()}, key{std::nullopt} {
    model.get().check(model.get().slots.size() == model.get().live.size() && model.get().slots.empty() == model.get().live.empty(), {});
}

Resource::Resource(Model& state, Handle<std::uint8_t> handle)
    : Resource{state} {
    bind(handle);
}

Resource::Resource(Resource&& source) noexcept
    : model{source.model}, owner{std::move(source.owner)}, key{source.key} {
    std::ranges::for_each(key, [this](Handle<std::uint8_t> handle) noexcept { model.get().hidden(handle); });
}

Resource::~Resource() {
    std::ranges::for_each(key, [this](Handle<std::uint8_t> handle) noexcept { model.get().hidden(handle); });
    const auto peer = owner ? std::exchange(model.get().peer, std::nullopt) : std::nullopt;
    std::ranges::for_each(peer, [this](Handle<std::uint8_t> target) {
        model.get().check(key && model.get().slots.remove(*key) == std::unexpected{Failure::missing}, target);
        model.get().retire(Command::remove, target);
    });
}

auto Resource::bind(Handle<std::uint8_t> handle) -> void {
    auto& state = model.get();
    const auto generation = ++state.attempts[handle.index];
    state.check(handle.pool == Model::pool && handle.generation == generation, handle);
    state.check(generation != 1U || handle.index + 1UZ == state.attempts.size() - state.available, handle);
    key = handle;
    *owner = handle;
    state.check(state.issued.emplace(handle, owner).second, handle);
}

}

namespace data::handles {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto violation(std::span<const std::uint8_t> bytes) -> std::optional<std::string> {
    FuzzedDataProvider input{bytes.data(), bytes.size()};
    std::map<Handle<std::uint8_t>, std::weak_ptr<Handle<std::uint8_t>>> issued;
    std::optional<Violation> failed;
    const auto steps = std::views::indices(bytes.size());
    const auto refused = [&] {
        Model model{.issued = issued, .failed = failed};
        return std::ranges::find_if(steps,
            [&](std::size_t) { return input.remaining_bytes() != 0UZ && (model.apply(input.PickValueInArray(magic_enum::enum_values<Command>()), input).has_value() || model.inspect().has_value()); });
    }();
    return failed
        .transform([&](const Violation& hit) {
            return std::format("{}:{} {} key {}:{}:{}",
                hit.location.function_name(),
                hit.location.line(),
                refused == std::ranges::end(steps) ? std::string{"at teardown"} : std::format("step {}", *refused),
                hit.key.pool,
                hit.key.index,
                hit.key.generation);
        })
        .or_else([&] {
            const auto leaked = std::ranges::find_if(issued, [](const auto& record) static noexcept { return !record.second.expired(); });
            return leaked == issued.end() ? std::nullopt : std::optional{std::format("teardown leaked key {}:{}:{}", leaked->first.pool, leaked->first.index, leaked->first.generation)};
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t* bytes, std::size_t length);

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t* bytes, std::size_t length) {
    std::ranges::for_each(data::handles::violation(std::views::counted(bytes, static_cast<std::ptrdiff_t>(length))), [](const std::string& failure) static {
        std::println(stderr, "Slot map oracle failed: {}", failure);
        std::abort();
    });
    return 0;
}
