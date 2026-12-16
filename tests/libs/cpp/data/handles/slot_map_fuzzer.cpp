#include <fuzzer/FuzzedDataProvider.h>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <exception>
#include <expected>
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
#include <type_traits>
#include <utility>

#include "data/handles/slot_map.hpp"

namespace {

using data::handles::Handle;
using data::handles::Slot_map;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Command : std::uint8_t { accept, decline, remove, take, throwing, nested, refused_outer, throwing_outer, release_peer };

// --- [ERRORS] --------------------------------------------------------------------------

enum class Failure : std::uint8_t { declined, thrown, missing, out_of_range, mismatched };

template <std::invocable Work>
auto contain(Work work) -> std::invoke_result_t<Work> try {
    return std::invoke(work);
} catch (const std::bad_alloc&) {
    return std::unexpected{Failure::thrown};
}

// --- [MODELS] --------------------------------------------------------------------------

struct Model;

struct Resource {
    Model& model;
    Handle<std::uint8_t> key;
    std::shared_ptr<Handle<std::uint8_t>> owner;

    Resource(Model& state, Handle<std::uint8_t> handle);
    ~Resource();
    Resource(Resource&& source) noexcept;
    Resource(const Resource&) = delete;
    auto operator=(const Resource&) -> Resource& = delete;
    auto operator=(Resource&&) -> Resource& = delete;
};

struct Model {
    std::map<Handle<std::uint8_t>, std::weak_ptr<Handle<std::uint8_t>>>& issued;
    std::map<Handle<std::uint8_t>, const Resource*> live{};
    std::optional<Handle<std::uint8_t>> peer{};
    std::size_t available{std::numeric_limits<std::uint8_t>::max()};
    std::size_t step{};
    Slot_map<Resource, Handle<std::uint8_t>, Failure> slots{7U};

    auto require(bool holds, Handle<std::uint8_t> key, std::source_location location = std::source_location::current()) const noexcept -> void {
        holds ? void() : [&] [[noreturn]] {
            std::println(stderr, "{}:{} step {} key {}:{}:{}", location.function_name(), location.line(), step, key.pool, key.index, key.generation);
            std::abort();
        }();
    }

    auto candidates(Handle<std::uint8_t> key) const {
        const auto past = issued.empty() ? std::uint8_t{} : static_cast<std::uint8_t>(issued.rbegin()->first.index + 1U);
        const auto foreign = static_cast<std::uint8_t>(slots.serial() ^ 1U);
        return std::array{
            key,
            Handle<std::uint8_t>{key.index, key.generation, foreign},
            Handle<std::uint8_t>{key.index, static_cast<std::uint8_t>(key.generation + 1U), key.pool},
            Handle<std::uint8_t>{key.index, static_cast<std::uint8_t>(key.generation - 1U), key.pool},
            Handle<std::uint8_t>{past, key.generation, key.pool},
            Handle<std::uint8_t>{past, key.generation, foreign}
        };
    }

    auto hidden(Handle<std::uint8_t> key) const noexcept -> void {
        require(slots.find(key) == std::unexpected{Failure::missing}, key);
        require(slots.find({.index = key.index, .pool = key.pool}) == std::unexpected{Failure::missing}, key);
        require(std::ranges::none_of(slots.entries() | std::views::keys, [key](auto listed) { return listed.index == key.index; }), key);
    }

    auto owns(Handle<std::uint8_t> key, const Resource& resource) const noexcept -> bool {
        const auto record = issued.find(key);
        return record != issued.end() && resource.key == key && resource.owner.use_count() == 1 && resource.owner == record->second.lock();
    }

    auto inspect() const -> void {
        std::ranges::for_each(issued, [&](const auto& record) {
            const auto& [key, lifetime] = record;
            require(lifetime.use_count() == static_cast<long>(live.contains(key)), key);
            std::ranges::for_each(candidates(key), [&](auto candidate) {
                const auto expected = live.find(candidate);
                const auto found = slots.find(candidate);
                const auto failure = candidate.pool == slots.serial() ? Failure::missing : Failure::mismatched;
                require(expected == live.end() ? found == std::unexpected{failure} : found && std::addressof(found->get()) == expected->second, candidate);
            });
        });
        require(std::ranges::equal(slots.entries(), live, [&](const auto& entry, const auto& expected) {
            const auto& [key, resource] = entry;
            return key == expected.first && std::addressof(resource) == expected.second && owns(key, resource);
        }), {});
    }

    auto retire(Command command, Handle<std::uint8_t> key) -> void {
        const auto failure = key.pool == slots.serial() ? Failure::missing : Failure::mismatched;
        const auto record = live.extract(key);
        available += static_cast<std::size_t>(!record.empty() && key.generation + 1U < std::numeric_limits<std::uint8_t>::max());
        const auto transfer = [&](const Resource& taken) {
            require(!record.empty() && owns(key, taken), key);
            hidden(key);
        };
        const auto result = command == Command::take ? slots.take(key).transform(transfer) : slots.remove(key);
        require(record.empty() ? result == std::unexpected{failure} : result.has_value(), key);
    }

    auto issue(Command command) -> void {
        const auto room = available;
        std::optional<Handle<std::uint8_t>> reserved;
        const auto factory = [&](Handle<std::uint8_t>&& key) -> std::expected<Resource, Failure> {
            require(room != 0UZ && !reserved && key.pool == slots.serial(), key);
            require(key.index < std::numeric_limits<std::uint8_t>::max() && key.generation != 0U && key.generation < std::numeric_limits<std::uint8_t>::max(), key);
            require(std::ranges::none_of(live | std::views::keys, [key](auto held) { return held.index == key.index; }), key);
            reserved = key;
            --available;
            Resource resource{*this, key};
            hidden(key);
            require(slots.take(key) == std::unexpected{Failure::missing}, key);
            require(slots.remove(key) == std::unexpected{Failure::missing}, key);
            key = {};
            switch (command) {
            case Command::nested:
                issue(Command::accept);
                [[fallthrough]];
            case Command::accept:
                return resource;
            case Command::refused_outer:
                issue(Command::accept);
                [[fallthrough]];
            case Command::decline:
                return std::unexpected{Failure::declined};
            case Command::throwing_outer:
                issue(Command::accept);
                [[fallthrough]];
            case Command::throwing:
                std::rethrow_exception(std::make_exception_ptr(std::bad_alloc{}));
            case Command::take:
            case Command::remove:
            case Command::release_peer:
                __builtin_verbose_trap("slot map", "invalid factory command");
            }
            __builtin_verbose_trap("slot map", "invalid command");
        };
        const auto result = contain([&] { return slots.add(factory); });
        const auto key = reserved.value_or(Handle<std::uint8_t>{});
        require(reserved.has_value() == (room != 0UZ), key);
        const bool accepted = command == Command::accept || command == Command::nested;
        const auto refusal = command == Command::throwing || command == Command::throwing_outer ? Failure::thrown : Failure::declined;
        require(!reserved ? result == std::unexpected{Failure::out_of_range} : accepted ? result == key : result == std::unexpected{refusal}, key);
        available += static_cast<std::size_t>(reserved && !accepted && key.generation + 1U < std::numeric_limits<std::uint8_t>::max());
        const auto publish = [&] {
            const auto found = slots.find(key);
            require(found && owns(key, found->get()), key);
            require(live.emplace(key, std::addressof(found->get())).second, key);
        };
        reserved && accepted ? publish() : void();
    }

    auto apply(Command command, FuzzedDataProvider& input) -> void {
        switch (command) {
        case Command::remove:
        case Command::take: {
            const auto selected = issued.empty() ? Handle<std::uint8_t>{.generation = 1U, .pool = slots.serial()}
                                                 : std::next(issued.begin(), static_cast<std::ptrdiff_t>(input.ConsumeIntegralInRange<std::size_t>(0UZ, issued.size() - 1UZ)))->first;
            return retire(command, input.PickValueInArray(candidates(selected)));
        }
        case Command::release_peer: {
            std::ranges::for_each(std::views::indices(std::min(available, 2UZ)), [&](std::size_t) { issue(Command::accept); });
            const auto release = [&] {
                peer = live.rbegin()->first;
                retire(command, live.begin()->first);
                require(!peer, {});
            };
            return live.size() >= 2UZ ? release() : void();
        }
        case Command::accept:
        case Command::decline:
        case Command::throwing:
        case Command::nested:
        case Command::refused_outer:
        case Command::throwing_outer:
            return issue(command);
        }
        __builtin_verbose_trap("slot map", "invalid command");
    }
};

Resource::Resource(Model& state, Handle<std::uint8_t> handle)
    : model{state}, key{handle}, owner{std::make_shared<Handle<std::uint8_t>>(handle)} {
    model.require(model.issued.emplace(key, owner).second, key);
}

Resource::Resource(Resource&& source) noexcept
    : model{source.model}, key{source.key}, owner{std::move(source.owner)} {
    model.hidden(key);
}

Resource::~Resource() {
    model.hidden(key);
    owner && model.peer ? model.retire(Command::remove, *std::exchange(model.peer, std::nullopt)) : void();
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t* data, std::size_t size);

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t* data, std::size_t size) {
    FuzzedDataProvider input{data, size};
    std::map<Handle<std::uint8_t>, std::weak_ptr<Handle<std::uint8_t>>> issued;
    {
        Model model{.issued = issued};
        std::ranges::for_each(std::views::indices(size) | std::views::take_while([&input](std::size_t) { return input.remaining_bytes() != 0UZ; }), [&](std::size_t step) {
            model.step = step;
            model.apply(input.PickValueInArray(magic_enum::enum_values<Command>()), input);
            model.inspect();
        });
    }
    std::ranges::for_each(issued | std::views::values, [](const auto& owner) static { owner.expired() ? void() : std::abort(); });
    return 0;
}
