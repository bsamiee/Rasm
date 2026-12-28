#pragma once

#include <algorithm>
#include <array>
#include <atomic>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <map>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <stop_token>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "data/handles/slot_map.hpp"
#include "events.h"
#include "rhino/values/arguments.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/events.h"
#include "rhino/values/identities.hpp"
#include "rhino/values/registrations.hpp"
#include "rhino/values/threads.hpp"

namespace rhino::events {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto bit_for(rhino_event_kind kind) noexcept -> std::uint64_t {
    return std::to_underlying(kind) < std::numeric_limits<std::uint64_t>::digits ? std::uint64_t{1U} << std::to_underlying(kind) : 0U;
}

constexpr auto bits_between(rhino_event_kind first, rhino_event_kind last) noexcept -> std::uint64_t { return bit_for(last) | (bit_for(last) - bit_for(first)); }

inline constexpr auto rendering_kinds = bits_between(rhino_event_kind_lazy_timer, rhino_event_kind_texture_mapping_table_changed) | bit_for(rhino_event_kind_render_window_cloned);
inline constexpr auto render_window_kinds = bits_between(rhino_event_kind_render_window_channel, rhino_event_kind_render_window_post_effect_on_off);

// --- [TYPES] ---------------------------------------------------------------------------

// --- [EVENTS]

struct Document_origin {
    std::uint32_t serial{};
    std::optional<bool> headless{false};

    static auto from(const CRhinoDoc& document) -> Document_origin;

    static auto from(std::optional<const CRhinoDoc&> document) -> Document_origin;

    static auto from(const CRhinoObject& object) -> Document_origin;

    static auto from(std::uint32_t serial) -> Document_origin;

    auto combined_with(Document_origin other) const noexcept -> Document_origin;
};

struct Event_objects {
    std::vector<rhino_uuid> ids;
    std::vector<std::uint32_t> serials{};
    std::size_t split{};
};

struct Event_text {
    std::vector<std::uint16_t> units;
    std::size_t split;

    static auto from(const ON_wString& first, const ON_wString& second) -> std::optional<Event_text>;
};

struct Event {
    std::variant<Event_objects, Event_text> rows{};
    rhino_uuid id{};
    Document_origin document{};
    std::optional<std::uint32_t> reported_document{};
    std::uint32_t serial{};
    std::uint32_t value{};
    std::uint32_t previous{};
    std::int32_t index{};
    bool flag{};

    auto encode(rhino_event_kind kind) const -> rhino_event;
};

// --- [WATCHES]

class Subscription;
class Continuous_main_loop;

class Watcher : public values::Protected_region::Retire_node, public std::enable_shared_from_this<Watcher> {
public:
    virtual ~Watcher();

    template <std::derived_from<Watcher> Source>
    static auto shared(const std::same_as<ON_UUID> auto&... id) -> std::shared_ptr<Source> {
        [[clang::no_destroy]] static constinit const values::Unfair_lock gate{};
        [[clang::no_destroy]] static std::map<ON_UUID, std::weak_ptr<Source>, std::remove_cv_t<decltype(values::uuid_less)>> sources{};
        return gate.run([&] {
            std::erase_if(sources, [](const auto& entry) static { return entry.second.expired(); });
            auto& current = sources[std::array{id..., ON_nil_uuid}.front()];
            const auto remember = [&current](std::shared_ptr<Source> source) {
                current = source;
                return source;
            };
            auto held = current.lock();
            return held ? std::move(held) : remember(std::shared_ptr<Source>{new Source(id...), values::Release_on_main_thread<Source>{}});
        });
    }

protected:
    class Callback {
    public:
        explicit Callback(const Watcher& owner) noexcept;
        ~Callback() noexcept;

        auto owner(this const Callback& self [[clang::lifetimebound]]) noexcept -> std::optional<const Watcher&> { return values::borrowed(self.owner_.get()); }

    private:
        values::Protected_region region_;
        const std::shared_ptr<const Watcher> owner_;
    };

    auto interested(rhino_event_kind kind) const noexcept -> bool { return (wanted_.load(std::memory_order_acquire) & bit_for(kind)) != 0U; }

    auto ensure_attached() -> std::expected<void, values::Rhino_error>;

    auto attached() const noexcept -> bool { return attachment_ == Attachment::attached; }

    template <std::invocable Work>
    auto protect(Work work) const noexcept -> void {
        const Callback callback{*this};
        std::ranges::for_each(callback.owner(), [&](const Watcher&) { values::contain(std::move(work)); });
    }

    template <std::invocable Make>
    auto deliver(rhino_event_kind kind, Make make) noexcept -> void {
        protect([&] {
            const auto listeners = receiving(kind);
            auto event = listeners ? std::optional<Event>{std::invoke(std::move(make))} : std::nullopt;
            std::ranges::for_each(event, [&](Event& held) { deliver_to(listeners, kind, std::move(held)); });
        });
    }

    auto vote(const CRhinoDoc& document, std::span<std::int32_t> layers, bool quiet) -> std::optional<int>;

private:
    friend class Watchers;

    struct Listeners;
    struct Notice;
    class Queue;
    enum class Attachment : std::uint8_t { detached, attaching, attached };

    virtual auto attach() -> std::expected<void, values::Rhino_error> = 0;

    virtual auto unobserved(std::uint64_t) noexcept -> void {}

    auto receiving(rhino_event_kind kind) const noexcept -> std::shared_ptr<const Listeners>;

    auto including(const Subscription& subscription) const -> std::shared_ptr<const Listeners>;

    auto publish(std::shared_ptr<const Listeners> listeners) noexcept -> void;

    auto discard_inactive() noexcept -> void;

    static auto deliver_to(const std::shared_ptr<const Listeners>& listeners, rhino_event_kind kind, Event event) -> void;

    static inline constinit const values::Unfair_lock publication{};
    std::atomic<std::uint64_t> wanted_{0U};
    std::shared_ptr<const Listeners> listeners_{};
    Attachment attachment_{};
};

template <typename Host>
class Sdk_watcher : public Host, public Watcher {
public:
    template <typename... Arguments>
    explicit Sdk_watcher(const Arguments&... arguments)
        : Host(arguments...) {}

    ~Sdk_watcher() override {
        constexpr values::Overloaded unregister_sdk{[](CRhinoEventWatcher& sdk) static { sdk.UnRegister(); }, [](CRhinoEventWatcherEx& sdk) static { sdk.Unregister(); }};
        const auto registered = attached() ? std::optional<Host&>{*this} : std::nullopt;
        values::contain([&] { std::ranges::for_each(registered, unregister_sdk); });
    }

private:
    auto attach() -> std::expected<void, values::Rhino_error> final {
        this->Enable(false);
        constexpr values::Overloaded register_sdk{
            [](CRhinoEventWatcherEx& sdk) static { return values::require(sdk.Register(), values::Rhino_error::declined); },
            [](CRhinoEventWatcher& sdk) static -> std::expected<void, values::Rhino_error> {
                sdk.Register();
                return {};
            }
        };
        return register_sdk(*this).transform([this] { this->Enable(true); });
    }
};

struct Watch_source {
    std::uint64_t kinds;
    std::shared_ptr<Watcher> (*_Nonnull start)(const ON_UUID&);
};

class Watchers {
public:
    static constexpr std::uint32_t pool_count{2U};

    static auto application() -> std::shared_ptr<Sdk_watcher<CRhinoEventWatcher>>;

    Watchers(const ON_UUID& product, std::uint32_t first_pool, std::stop_token closing);

    auto watch(const rhino_watch& watch, rhino_watch_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error>;

    auto watch_document(const rhino_watch& watch, std::uint32_t document, rhino_watch_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error>;

    auto continue_main_loop() -> std::expected<rhino_handle, values::Rhino_error>;

    auto release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error>;

private:
    struct Watch_registration {
        std::shared_ptr<values::Registration<rhino_watch_callbacks>> registration;
        std::vector<std::shared_ptr<Watcher>> sources{};

        explicit Watch_registration(std::shared_ptr<values::Registration<rhino_watch_callbacks>> callbacks) noexcept;
        Watch_registration(Watch_registration&&) noexcept = default;
        ~Watch_registration() noexcept;
    };

    auto register_watch(const rhino_watch& watch, rhino_watch_callbacks callbacks, std::optional<std::uint32_t> document) -> std::expected<rhino_handle, values::Rhino_error>;

    auto attach(Watch_registration& registration, const rhino_watch& watch, const ON_UUID& subject) -> std::expected<void, values::Rhino_error>;

    const std::stop_token closing_;
    const ON_UUID product_;
    data::handles::Slot_map<Watch_registration, rhino_handle, values::Rhino_error> subscriptions_;
    data::handles::Slot_map<std::shared_ptr<Continuous_main_loop>, rhino_handle, values::Rhino_error> loops_;
};

class Close_registration;

struct Close_listener {
    std::shared_ptr<Close_registration> registration{};

    auto reset() noexcept -> void { registration.reset(); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto watch_sources() noexcept -> std::span<const Watch_source>;

auto rendering_watcher() -> std::shared_ptr<Watcher>;

auto render_window_watcher(const ON_UUID& subject) -> std::expected<std::shared_ptr<Watcher>, values::Rhino_error>;

auto on_close_document(std::function<void(CRhinoDoc&)> callback, std::optional<std::uint32_t> document = std::nullopt) -> std::expected<Close_listener, values::Rhino_error>;

}
