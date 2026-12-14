#pragma once

#include <algorithm>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/core/callbacks.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/main_thread.hpp"
#include "rhino/core/status.hpp"
#include "rhino/events/events.h"

namespace rasm::rhino::events {

// --- [MODELS] --------------------------------------------------------------------------

struct Watch {
    ON_UUID product;
    ON_UUID subject;
    rasm_rhino_headless_flags headless;

    auto headless_documents() const noexcept -> bool { return (headless & rasm_rhino_headless_flags_documents) != 0U; }

    auto headless_application() const noexcept -> bool { return (headless & rasm_rhino_headless_flags_application) != 0U; }

    friend auto operator==(const Watch&, const Watch&) -> bool = default;
};

constexpr auto bit_for(rasm_rhino_event_kind kind) noexcept -> std::uint64_t { return std::to_underlying(kind) < 64U ? std::uint64_t{1U} << std::to_underlying(kind) : 0U; }

constexpr auto bits_between(rasm_rhino_event_kind first, rasm_rhino_event_kind last) noexcept -> std::uint64_t { return bit_for(last) | (bit_for(last) - bit_for(first)); }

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

    template <typename Value, std::ranges::forward_range First, std::ranges::forward_range Second>
    auto with_groups(std::vector<Value> Event::* member, First&& first, Second&& second) && -> Event {
        auto& rows = this->*member;
        rows.reserve(static_cast<std::size_t>(std::ranges::distance(first) + std::ranges::distance(second)));
        rows.append_range(std::forward<First>(first));
        split = rows.size();
        rows.append_range(std::forward<Second>(second));
        return std::move(*this);
    }

    auto encode(rasm_rhino_event_kind kind, std::span<std::int32_t> layers = {}) const -> rasm_rhino_event {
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
            .kind = kind,
            .document = document,
            .serial = serial,
            .value = value,
            .previous = previous,
            .index = index,
            .flag = flag,
            .reserved = {},
        };
    }
};

enum class Delivery : std::uint8_t {
    posted,
    inline_observers,
};

// --- [SERVICES] ------------------------------------------------------------------------

class Subscription {
public:
    Subscription(std::uint64_t kinds, rasm_rhino_event_watcher_callbacks callbacks, std::shared_ptr<const std::atomic<bool>> open)
        : kinds_{kinds}, open_{std::move(open)}, registration_{std::in_place, callbacks}, inline_{callbacks.observe_inline} {}

    auto adopt() noexcept -> void {
        registration_->adopt();
        active_.store(true, std::memory_order_release);
    }

    auto release() noexcept -> void {
        active_.store(false, std::memory_order_release);
        const auto registration = std::exchange(registration_, std::nullopt);
    }

    auto receives(rasm_rhino_event_kind kind) const noexcept -> bool { return active() && (kinds_ & bit_for(kind)) != 0U; }

private:
    friend class State;
    friend class Watcher;

    auto ask(const rasm_rhino_event& event) const -> std::expected<void, Refusal> {
        return registration_->ask(event).and_then([this] { return require(active(), Refusal::missing); });
    }

    auto active() const noexcept -> bool { return open_->load(std::memory_order_acquire) && active_.load(std::memory_order_acquire); }

    std::uint64_t kinds_;
    std::shared_ptr<const std::atomic<bool>> open_;
    std::optional<Registration<rasm_rhino_event_watcher_callbacks>> registration_;
    bool inline_;
    std::atomic<bool> active_{false};
};

class Watcher {
public:
    explicit Watcher(const Watch& watch)
        : watch_{watch} {}

    Watcher(Watcher&&) = delete("Rhino calls its watcher at its registered address");
    auto operator=(Watcher&&) -> Watcher& = delete("Rhino calls its watcher at its registered address");

    virtual ~Watcher();

    auto configuration() const noexcept -> const Watch& { return watch_; }

    virtual auto enable() -> std::expected<void, Refusal> = 0;

    virtual auto disable() -> void = 0;

    auto subscribe(const std::shared_ptr<Subscription>& subscription) -> void;

protected:
    auto shows_application() const -> bool { return watch_.headless_application() || !RhinoApp().IsHeadless(); }

    auto shows_document(std::uint32_t serial) const -> bool {
        return watch_.headless_documents() || !borrowed(CRhinoDoc::FromRuntimeSerialNumber(serial)).transform(&CRhinoDoc::IsHeadless).value_or(false);
    }

    auto interested(rasm_rhino_event_kind kind) const -> bool;

    template <std::invocable Make>
    auto deliver(rasm_rhino_event_kind kind, Make make, Delivery mode = Delivery::posted) const -> void {
        std::ranges::for_each(std::views::single(kind) | std::views::filter(std::bind_front(&Watcher::covers, this)), [&](rasm_rhino_event_kind raised) {
            contain([&] {
                const Protected_region region;
                const auto listeners = receiving(raised);
                auto payload = listeners ? std::optional<Event>{std::invoke(make)} : std::nullopt;
                std::ranges::for_each(payload, [&](Event& event) { deliver_to(listeners, raised, std::move(event), mode); });
            });
        });
    }

    auto ask(rasm_rhino_event_kind kind, std::span<const std::int32_t> layers, const Event& event) const -> std::optional<std::vector<std::int32_t>>;

private:
    friend class State;

    struct Listeners {
        std::vector<std::shared_ptr<Subscription>> rows;
        std::uint64_t kinds;
    };

    enum class Audience : std::uint8_t {
        all,
        observers,
        subscribers,
    };

    struct Notice;
    class Posted_events;

    auto covers(rasm_rhino_event_kind kind) const noexcept -> bool { return (kinds_.load(std::memory_order_relaxed) & bit_for(kind)) != 0U; }

    auto listeners() const noexcept -> std::shared_ptr<const Listeners> {
        return gate_.run([this] noexcept { return listeners_; });
    }

    auto receiving(rasm_rhino_event_kind kind) const -> std::shared_ptr<const Listeners>;

    auto listeners_with(const std::shared_ptr<Subscription>& subscription) const -> std::shared_ptr<const Listeners>;

    auto publish(std::shared_ptr<const Listeners> listeners) noexcept -> void;

    auto drop_released() noexcept -> void;

    static auto recipients(const Listeners& listeners [[clang::lifetimebound]], rasm_rhino_event_kind kind, Audience audience);

    static auto deliver_to(const std::shared_ptr<const Listeners>& listeners, rasm_rhino_event_kind kind, Event event, Delivery mode) -> void;

    std::atomic<std::uint64_t> kinds_{0U};
    std::shared_ptr<const Listeners> listeners_{};
    Unfair_lock gate_;
    Watch watch_;
};

template <typename Sdk>
class Sdk_watcher : public Sdk, public Watcher {
public:
    template <typename... Arguments>
    explicit Sdk_watcher(const Watch& watch, const Arguments&... arguments)
        : Sdk(arguments...), Watcher{watch} {}

    auto enable() -> std::expected<void, Refusal> override {
        this->Enable(true);
        return require(this->IsEnabled(), Refusal::declined);
    }

    auto disable() -> void override { this->Enable(false); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

struct Watcher_factory {
    std::uint64_t kinds;
    auto (*make)(const Watch& watch) -> std::unique_ptr<Watcher>;
};

auto classic_factory(rasm_rhino_event_kind kind) -> std::optional<Watcher_factory>;

auto notification_factory(rasm_rhino_event_kind kind) -> std::optional<Watcher_factory>;

auto rdk_factory(rasm_rhino_event_kind kind) -> std::optional<Watcher_factory>;

inline constexpr auto render_window_kinds = bits_between(rasm_rhino_event_kind_render_window_channel, rasm_rhino_event_kind_render_window_post_effect_on_off);

}
