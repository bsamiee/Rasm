#pragma once

#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <atomic>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/handles/slot_map.hpp"
#include "rhino/events/events.h"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"

namespace rhino::events {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto bit_for(rhino_event_kind kind) noexcept -> std::uint64_t { return std::to_underlying(kind) < 64U ? std::uint64_t{1U} << std::to_underlying(kind) : 0U; }

constexpr auto bits_between(rhino_event_kind first, rhino_event_kind last) noexcept -> std::uint64_t { return bit_for(last) | (bit_for(last) - bit_for(first)); }

inline constexpr auto application_kinds = bits_between(rhino_event_kind_update_object_mesh, rhino_event_kind_object_replaced) | bit_for(rhino_event_kind_clear_object_selection);
inline constexpr auto notification_kinds = bits_between(rhino_event_kind_change_object_select_state, rhino_event_kind_ui_file_macro_modified);
inline constexpr auto rendering_kinds = bits_between(rhino_event_kind_lazy_timer, rhino_event_kind_texture_mapping_table_changed) | bit_for(rhino_event_kind_render_window_cloned);
inline constexpr auto render_window_kinds = bits_between(rhino_event_kind_render_window_channel, rhino_event_kind_render_window_post_effect_on_off);
inline constexpr auto all_kinds = application_kinds | notification_kinds | rendering_kinds | render_window_kinds;
inline constexpr std::uint64_t extension_kind_bit = std::uint64_t{1U} << 63U;

static_assert(std::popcount(all_kinds) == std::ssize(magic_enum::enum_values<rhino_event_kind>()));
static_assert(std::popcount(application_kinds) + std::popcount(notification_kinds) + std::popcount(rendering_kinds) + std::popcount(render_window_kinds) == std::popcount(all_kinds));
static_assert((all_kinds & extension_kind_bit) == 0U);

// --- [MODELS] --------------------------------------------------------------------------

struct Event {
    std::vector<std::uint32_t> numbers{};
    std::vector<rhino_uuid> ids{};
    std::vector<std::uint16_t> text{};
    std::size_t split{};
    rhino_uuid id{};
    std::uint32_t document{};
    std::uint32_t serial{};
    std::uint32_t value{};
    std::uint32_t previous{};
    std::int32_t index{};
    bool flag{};
    std::optional<bool> headless_document{};

    template <typename Value, std::ranges::input_range First, std::ranges::input_range Second>
    auto with_groups(std::vector<Value> Event::* member, First&& first, Second&& second) && -> Event {
        auto& rows = this->*member;
        constexpr values::Overloaded reserve{
            [](auto& target, const std::ranges::sized_range auto& left, const std::ranges::sized_range auto& right) static { target.reserve(std::ranges::size(left) + std::ranges::size(right)); },
            [](auto&, const auto&, const auto&) static noexcept {}
        };
        reserve(rows, first, second);
        rows.append_range(std::forward<First>(first));
        split = rows.size();
        rows.append_range(std::forward<Second>(second));
        return std::move(*this);
    }

    auto with_texts(const auto& first, const auto& second) && -> Event {
        values::Text_rows rows;
        return std::move(*this).with_groups(&Event::text, rows.units(first), rows.units(second));
    }

    auto encode(rhino_event_kind kind, std::span<std::int32_t> layers = {}) const -> rhino_event {
        return {
            .ids = ids.data(),
            .numbers = numbers.data(),
            .layers = layers.data(),
            .id_count = ids.size(),
            .number_count = numbers.size(),
            .layer_count = layers.size(),
            .split = split,
            .text = {.units = text.data(), .count = text.size()},
            .id = id,
            .kind = kind,
            .document = document,
            .serial = serial,
            .value = value,
            .previous = previous,
            .index = index,
            .flag = flag,
            .reserved = {}
        };
    }
};

// --- [SERVICES] ------------------------------------------------------------------------

class Subscription;

class Watcher : public values::Protected_region::Retire_node, public std::enable_shared_from_this<Watcher> {
public:
    explicit Watcher(std::uint64_t covers, ON_UUID subject = ON_nil_uuid) noexcept
        : covers_{covers}, subject_{subject} {}

    Watcher(const Watcher&) = delete;
    auto operator=(const Watcher&) -> Watcher& = delete;
    Watcher(Watcher&&) = delete("Rhino calls its watcher at its registered address");
    auto operator=(Watcher&&) -> Watcher& = delete("Rhino calls its watcher at its registered address");

    virtual ~Watcher();

protected:
    class Callback {
    public:
        Callback() noexcept;
        Callback(const Callback&) = delete;
        auto operator=(const Callback&) -> Callback& = delete;
        ~Callback() noexcept;

    private:
        values::Protected_region region_;
    };

    auto subject() const noexcept -> const ON_UUID& { return subject_; }

    auto interested(rhino_event_kind kind) const noexcept -> bool { return (wanted_.load(std::memory_order_acquire) & bit_for(kind)) != 0U; }

    virtual auto needed() const noexcept -> bool { return false; }

    auto ensure_attached() -> std::expected<void, values::Rhino_error>;

    virtual auto enable(bool) -> void {}

    auto prune() noexcept -> void;

    template <std::invocable Make>
    auto deliver(rhino_event_kind kind, Make make) -> void {
        values::contain([&] {
            const values::Protected_region region;
            const auto listeners = receiving(kind);
            const auto watcher = listeners ? weak_from_this().lock() : nullptr;
            auto payload = watcher ? std::optional<Event>{std::invoke(std::move(make))} : std::nullopt;
            std::ranges::for_each(payload, [&](Event& event) { deliver_to(listeners, kind, std::move(event)); });
        });
    }

    auto vote(std::span<const std::int32_t> layers, const Event& event) -> std::optional<std::vector<std::int32_t>>;

private:
    friend class Watchers;

    struct Listeners;
    struct Notice;
    class Queue;
    enum class Delivery : std::uint8_t { all, inline_only, posted_only };

    virtual auto attach() -> std::expected<void, values::Rhino_error> = 0;

    auto receiving(rhino_event_kind kind) const -> std::shared_ptr<const Listeners>;

    auto including(const std::shared_ptr<Subscription>& subscription) const -> std::shared_ptr<const Listeners>;

    auto publish(std::shared_ptr<const Listeners> listeners) noexcept -> void;

    static auto recipients(const Listeners& listeners [[clang::lifetimebound]], rhino_event_kind kind, rhino_headless_flags origin, Delivery delivery);

    static auto deliver_to(const std::shared_ptr<const Listeners>& listeners, rhino_event_kind kind, Event event) -> void;

    std::uint64_t covers_;
    std::atomic<std::uint64_t> wanted_{0U};
    std::shared_ptr<const Listeners> listeners_{};
    const ON_UUID subject_;
    values::Unfair_lock gate_{};
    bool attached_{};
};

template <typename Sdk>
class Sdk_watcher : public Sdk, public Watcher {
public:
    template <typename... Arguments>
    explicit Sdk_watcher(std::uint64_t covers, const Arguments&... arguments)
        : Sdk(arguments...), Watcher{covers} {}

    Sdk_watcher(const Sdk_watcher&) = delete;
    auto operator=(const Sdk_watcher&) -> Sdk_watcher& = delete;
    Sdk_watcher(Sdk_watcher&&) = delete;
    auto operator=(Sdk_watcher&&) -> Sdk_watcher& = delete;

    ~Sdk_watcher() override {
        values::contain([this] { enable(false); });
    }

protected:
    auto enable(bool on) -> void final { this->Enable(on); }

private:
    friend class Watchers;

    auto attach() -> std::expected<void, values::Rhino_error> final {
        enable(false);
        constexpr values::Overloaded register_sdk{
            [](auto& sdk) static -> std::expected<void, values::Rhino_error>
                requires std::same_as<decltype(sdk.Register()), bool>
            { return values::require(sdk.Register(), values::Rhino_error::declined); },
            [](auto& sdk) static -> std::expected<void, values::Rhino_error> {
                sdk.Register();
                return {};
            }
            };
        return register_sdk(*static_cast<Sdk*>(this));
    }
};

class Watchers {
public:
    static constexpr std::uint32_t pool_count{2U};

    static auto application() -> std::shared_ptr<Sdk_watcher<CRhinoEventWatcher>>;

    Watchers(const ON_UUID& product, std::uint32_t first_pool);

    Watchers(const Watchers&) = delete;
    auto operator=(const Watchers&) -> Watchers& = delete;
    Watchers(Watchers&&) = delete("watchers own SDK registrations and subscription handles");
    auto operator=(Watchers&&) -> Watchers& = delete("watchers own SDK registrations and subscription handles");

    ~Watchers();

    auto watch(const rhino_watch& watch, rhino_watch_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error>;

    auto continue_main_loop() -> std::expected<rhino_handle, values::Rhino_error>;

    auto release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error>;

    auto close() noexcept -> void;

private:
    class Continuous_loop;

    struct Binding {
        std::shared_ptr<Subscription> subscription;
        std::vector<std::shared_ptr<Watcher>> sources;

        auto release() noexcept -> void;
    };

    auto targets(const rhino_watch& watch, const ON_UUID& subject) -> std::expected<std::vector<std::shared_ptr<Watcher>>, values::Rhino_error>;

    std::shared_ptr<std::atomic<bool>> open_;
    data::handles::Slot_map<Binding, rhino_handle, values::Rhino_error> subscriptions_;
    data::handles::Slot_map<std::shared_ptr<Continuous_loop>, rhino_handle, values::Rhino_error> loops_;
    std::vector<std::shared_ptr<Watcher>> sources_{};
};

class Application_watcher;
class Close_registration;

class Close_listener {
public:
    Close_listener() noexcept = default;
    Close_listener(const Close_listener&) = delete;
    auto operator=(const Close_listener&) -> Close_listener& = delete;
    Close_listener(Close_listener&& other) noexcept;
    auto operator=(Close_listener&& other) noexcept -> Close_listener&;
    ~Close_listener() noexcept;

    auto reset() noexcept -> void;

private:
    friend auto on_close_document(std::function<void(CRhinoDoc&)> callback, std::optional<std::uint32_t> document) -> std::expected<Close_listener, values::Rhino_error>;
    Close_listener(std::shared_ptr<Application_watcher> watcher, std::shared_ptr<Close_registration> registration) noexcept;

    std::shared_ptr<Application_watcher> watcher_{};
    std::shared_ptr<Close_registration> registration_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto on_close_document(std::function<void(CRhinoDoc&)> callback, std::optional<std::uint32_t> document = std::nullopt) -> std::expected<Close_listener, values::Rhino_error>;

auto notification_watchers(const ON_UUID& product) -> std::vector<std::shared_ptr<Watcher>>;

auto rendering_watcher() -> std::shared_ptr<Watcher>;

auto render_window_watcher(const ON_UUID& subject) -> std::expected<std::shared_ptr<Watcher>, values::Rhino_error>;

}
