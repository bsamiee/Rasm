#pragma once

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <span>
#include <utility>
#include <vector>

#include "rhino/events/events.h"
#include "rhino/runtime/callbacks.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/main_thread.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::events {

// --- [MODELS] --------------------------------------------------------------------------

struct Watch {
    ON_UUID product;
    rasm_rhino_event_kind kind;
    bool headless_documents;
    bool headless_application;

    friend auto operator==(const Watch&, const Watch&) -> bool = default;
};

struct Event {
    std::vector<std::uint32_t> numbers{};
    std::vector<rasm_rhino_uuid> ids{};
    std::vector<std::uint16_t> text{};
    std::size_t split{};
    rasm_rhino_uuid id{};
    std::uint32_t document{};
    std::uint32_t serial{};
    std::uint32_t value{};
    std::uint32_t previous{};
    std::int32_t index{};
    bool flag{};

    auto encode(std::span<std::int32_t> layers) const -> rasm_rhino_event {
        return {
            .ids = ids.data(),
            .numbers = numbers.data(),
            .text = text.data(),
            .layers = layers.data(),
            .id_count = ids.size(),
            .number_count = numbers.size(),
            .text_count = text.size(),
            .layer_count = layers.size(),
            .split = split,
            .id = id,
            .document = document,
            .serial = serial,
            .value = value,
            .previous = previous,
            .index = index,
            .flag = flag,
        };
    }
};

// --- [SERVICES] ------------------------------------------------------------------------

class Watcher : public std::enable_shared_from_this<Watcher> {
public:
    // --- [LIFETIME]

    explicit Watcher(const Watch& watch)
        : watch_{watch} {}

    Watcher(const Watcher&) = delete("Rhino calls each watcher at its registered address while attached");
    Watcher(Watcher&&) = delete("Rhino calls each watcher at its registered address while attached");
    auto operator=(const Watcher&) -> Watcher& = delete("Rhino calls each watcher at its registered address while attached");
    auto operator=(Watcher&&) -> Watcher& = delete("Rhino calls each watcher at its registered address while attached");

    virtual ~Watcher();

    // --- [SUBSCRIPTION]

    auto idle_for(const Watch& watch) const -> bool { return !registration_ && watch_ == watch; }

    auto attach(rasm_rhino_event_watcher_callbacks callbacks, const ON_UUID& subject) -> std::expected<void, Refusal> {
        Registration<rasm_rhino_event_watcher_callbacks> staged{callbacks};
        return enable(subject).transform([this, &staged] noexcept {
            registration_.emplace(std::move(staged));
            epoch_.fetch_add(1U, std::memory_order_relaxed);
            registration_->adopt();
        });
    }

    auto detach() -> void {
        epoch_.fetch_add(1U, std::memory_order_relaxed);
        disable();
        registration_.reset();
    }

protected:
    virtual auto enable(const ON_UUID& subject) -> std::expected<void, Refusal> = 0;

    virtual auto disable() -> void = 0;

private:
    Watch watch_;
    std::atomic<std::uint64_t> epoch_{0U};
    std::optional<Registration<rasm_rhino_event_watcher_callbacks>> registration_;

    // --- [DELIVERY]

protected:
    auto kind() const noexcept -> rasm_rhino_event_kind { return watch_.kind; }

    auto allows_headless_documents() const noexcept -> bool { return watch_.headless_documents; }

    auto allows_headless_application() const noexcept -> bool { return watch_.headless_application; }

    auto ask(rasm_rhino_event_kind event_kind, std::span<std::int32_t> layers, Event event) const -> std::expected<void, Refusal> {
        const std::optional<std::uint64_t> current = epoch_for(event_kind);
        return require(current && ::RhinoIsMainThread(), Refusal::missing).and_then([&] { return registration_->ask(event.encode(layers)); }).and_then([&] {
            return require(epoch_.load(std::memory_order_relaxed) == *current, Refusal::missing);
        });
    }

    auto deliver(rasm_rhino_event_kind event_kind, Event event) -> void {
        const std::optional<std::uint64_t> current = epoch_for(event_kind);
        if (!current) {
            return;
        }
        post([weak = weak_from_this(), posted = *current, held = std::move(event)] {
            if (const std::shared_ptr<Watcher> self = weak.lock(); self != nullptr && self->epoch_.load(std::memory_order_relaxed) == posted) {
                self->registration_->notify(held.encode({}));
            }
        });
    }

private:
    auto epoch_for(rasm_rhino_event_kind event_kind) const noexcept -> std::optional<std::uint64_t> {
        const std::uint64_t current = epoch_.load(std::memory_order_relaxed);
        return event_kind == watch_.kind && current % 2U == 1U ? std::optional{current} : std::nullopt;
    }
};

template <typename Sdk>
class Sdk_watcher : public Sdk, public Watcher {
public:
    template <typename... Arguments>
    explicit Sdk_watcher(const Watch& watch, const Arguments&... arguments)
        : Sdk(arguments...), Watcher{watch} {}

protected:
    auto enable(const ON_UUID& subject) -> std::expected<void, Refusal> override {
        return require(ON_UuidIsNil(subject), Refusal::invalid).and_then([this] {
            this->Enable(true);
            return require(this->IsEnabled(), Refusal::declined);
        });
    }

    auto disable() -> void override { this->Enable(false); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

using Watcher_factory = auto (*)(const Watch& watch) -> std::expected<std::shared_ptr<Watcher>, Refusal>;

auto classic_factory(rasm_rhino_event_kind kind) -> std::optional<Watcher_factory>;

auto notification_factory(rasm_rhino_event_kind kind) -> std::optional<Watcher_factory>;

auto rdk_factory(rasm_rhino_event_kind kind) -> std::optional<Watcher_factory>;

}
