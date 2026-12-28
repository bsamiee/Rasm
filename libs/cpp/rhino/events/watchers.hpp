#pragma once

#include <algorithm>
#include <array>
#include <atomic>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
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

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "events.h"
#include "rhino/arguments.hpp"
#include "rhino/buffers.h"
#include "rhino/callbacks.hpp"
#include "rhino/events.h"
#include "rhino/identities.hpp"
#include "rhino/registrations.hpp"
#include "rhino/slot_map.hpp"

namespace rhino::events {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto kinds_between(rhino_event_flags first, rhino_event_flags last) noexcept -> std::uint64_t { return last | (last - first); }

inline constexpr auto rendering_kinds = kinds_between(rhino_event_flags_lazy_timer, rhino_event_flags_texture_mapping_table_changed) | rhino_event_flags_render_window_cloned;
inline constexpr auto render_window_kinds = kinds_between(rhino_event_flags_render_window_channel, rhino_event_flags_render_window_post_effect_on_off);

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

struct Event_text {
    std::vector<std::uint16_t> units{};
    std::size_t split{};

    static auto from(const ON_wString& first, const ON_wString& second) -> std::optional<Event_text>;

    auto first() const noexcept -> rhino_text { return {.units = units.data(), .count = split}; }

    auto second() const noexcept -> rhino_text { return {.units = std::span{units}.subspan(split).data(), .count = units.size() - split}; }
};

struct Event_selection {
    std::vector<rhino_object_revision> selected{};
    std::vector<rhino_object_revision> deselected{};
    std::int32_t cleared{};
};

struct Event_alias {
    Event_text previous{};
    rhino_alias_event alias{};
};

struct Event_content {
    rhino_content_event content{};
    Event_text text{};
};

struct Event_contents {
    std::vector<rhino_uuid> contents{};
    std::vector<rhino_uuid> editable{};
    std::vector<rhino_uuid> excluded_engines{};
    rhino_uuid editor{};
    bool name_loaded{};
};

struct Event {
    std::variant<std::monostate, rhino_object_event, Event_selection, Event_alias, rhino_document_event, Event_content, Event_contents, rhino_render_event, rhino_toolbar_event, rhino_uuid> data{};
    Document_origin document{};

    auto concerns(std::uint32_t serial) const noexcept -> bool;

    auto encode(rhino_event_flags kind) const -> rhino_event;
};

// --- [WATCHES]

struct Subscription;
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
            return held ? std::move(held) : remember(std::shared_ptr<Source>{new Source(id...), Release{}});
        });
    }

protected:
    class Callback {
    public:
        explicit Callback(const Watcher& owner) noexcept;
        ~Callback() noexcept;

        auto owner(this const Callback& self [[clang::lifetimebound]]) noexcept -> std::optional<const Watcher&> { return data::outcomes::borrowed(self.owner_.get()); }

    private:
        values::Protected_region region_;
        const bool main_;
        const std::shared_ptr<const Watcher> owner_;
    };

    auto interested(rhino_event_flags kind) const noexcept -> bool { return (wanted_.load(std::memory_order_acquire) & kind) != 0U; }

    static auto closing(const CRhinoDoc& document) -> void;

    auto ensure_attached() -> std::expected<void, values::Rhino_error>;

    auto attached() const noexcept -> bool { return attached_; }

    auto keep() -> void { kept_ = shared_from_this(); }

    template <std::invocable Work>
    auto protect(Work work) const noexcept -> void {
        const Callback callback{*this};
        std::ranges::for_each(callback.owner(), [&](const Watcher&) { values::contain(std::move(work)); });
    }

    template <std::invocable Make>
    auto deliver(rhino_event_flags kind, Make make) noexcept -> void {
        const auto raise = [&] {
            auto listeners = receiving(kind);
            auto event = listeners ? std::optional<Event>{std::invoke(std::move(make))} : std::nullopt;
            std::ranges::for_each(event, [&](Event& held) { deliver_to(std::move(listeners), kind, std::move(held)); });
        };
        std::ranges::for_each(interested(kind) ? std::optional{raise} : std::nullopt, [this](const auto& wanted) { protect(wanted); });
    }

    auto vote(const CRhinoDoc& document, std::span<std::int32_t> layers, bool quiet) -> std::optional<int>;

private:
    friend class Watchers;

    struct Listeners;
    struct Notice;
    class Queue;

    struct Release {
        static auto operator()(Watcher* _Nullable source) noexcept -> void;
    };

    virtual auto attach() -> std::expected<void, values::Rhino_error> = 0;

    virtual auto detach() noexcept -> void {}

    virtual auto unobserved(std::uint64_t) noexcept -> void {}

    auto receiving(rhino_event_flags kind) const noexcept -> std::shared_ptr<const Listeners>;

    auto listeners_with(std::optional<const Subscription&> added) const -> std::shared_ptr<const Listeners>;

    auto publish(std::shared_ptr<const Listeners> listeners) noexcept -> std::uint64_t;

    auto drop_retired() noexcept -> void;

    static auto deliver_to(std::shared_ptr<const Listeners> listeners, rhino_event_flags kind, Event event) -> void;

    static inline constinit const values::Unfair_lock publication{};
    std::atomic<std::uint64_t> wanted_{0U};
    std::shared_ptr<const Listeners> listeners_{};
    std::shared_ptr<const Watcher> kept_{};
    bool attached_{};
};

template <typename Host>
class Sdk_watcher : public Host, public Watcher {
public:
    template <typename... Arguments>
    explicit Sdk_watcher(const Arguments&... arguments)
        : Host(arguments...) {}

private:
    auto attach() -> std::expected<void, values::Rhino_error> final {
        this->Enable(false);
        constexpr data::outcomes::Overloaded register_sdk{
            [](CRhinoEventWatcherEx& sdk) static { return values::require(sdk.Register(), values::Rhino_error::declined); },
            [](CRhinoEventWatcher& sdk) static -> std::expected<void, values::Rhino_error> {
                sdk.Register();
                return {};
            }
        };
        return register_sdk(*this).transform([this] {
            keep();
            this->Enable(true);
        });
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

    auto attach(Watch_registration& registration, const rhino_watch& watch, const ON_UUID& subject) -> std::expected<void, values::Rhino_error>;

    const std::stop_token closing_;
    const ON_UUID product_;
    values::Slot_map<Watch_registration> subscriptions_;
    values::Slot_map<std::shared_ptr<Continuous_main_loop>> loops_;
};

struct Close_observer;

struct Close_listener {
    std::shared_ptr<const Close_observer> observer{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto revision_of(const CRhinoObject& object) -> rhino_object_revision;

auto watch_sources() noexcept -> std::span<const Watch_source>;

auto rendering_watcher() -> std::shared_ptr<Watcher>;

auto render_window_watcher(const ON_UUID& subject) -> std::expected<std::shared_ptr<Watcher>, values::Rhino_error>;

auto on_close_document(std::function<void(CRhinoDoc&)> callback, std::optional<std::uint32_t> document = std::nullopt) -> std::expected<Close_listener, values::Rhino_error>;

}
