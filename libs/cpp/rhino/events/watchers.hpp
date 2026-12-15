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

#include "data/handles/pool.hpp"
#include "rhino/events/events.h"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"
#include "rhino/values/registrations.hpp"
#include "rhino/values/retirement.hpp"

namespace rhino::events {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto bit_for(rasm_rhino_event_kind kind) noexcept -> std::uint64_t { return std::to_underlying(kind) < 64U ? std::uint64_t{1U} << std::to_underlying(kind) : 0U; }

constexpr auto bits_between(rasm_rhino_event_kind first, rasm_rhino_event_kind last) noexcept -> std::uint64_t { return bit_for(last) | (bit_for(last) - bit_for(first)); }

inline constexpr auto application_kinds = bits_between(rasm_rhino_event_kind_update_object_mesh, rasm_rhino_event_kind_object_replaced);
inline constexpr auto notification_kinds = bits_between(rasm_rhino_event_kind_change_object_select_state, rasm_rhino_event_kind_ui_file_macro_modified);
inline constexpr auto rendering_kinds = bits_between(rasm_rhino_event_kind_lazy_timer, rasm_rhino_event_kind_texture_mapping_table_changed);
inline constexpr auto render_window_kinds = bits_between(rasm_rhino_event_kind_render_window_channel, rasm_rhino_event_kind_render_window_post_effect_on_off);
inline constexpr auto all_kinds = application_kinds | notification_kinds | rendering_kinds | render_window_kinds;
inline constexpr auto question_kinds = bit_for(rasm_rhino_event_kind_delete_layer_check);
inline constexpr auto callback_kinds = bit_for(rasm_rhino_event_kind_before_post_read_view_update)
                                       | bits_between(rasm_rhino_event_kind_display_update_begin, rasm_rhino_event_kind_display_update_ended)
                                       | bits_between(rasm_rhino_event_kind_content_blossom_begin, rasm_rhino_event_kind_content_blossom_end)
                                       | bits_between(rasm_rhino_event_kind_factory_deleting, rasm_rhino_event_kind_factory_deleted);

static_assert(std::popcount(all_kinds) == std::ssize(magic_enum::enum_values<rasm_rhino_event_kind>()));
static_assert(std::popcount(application_kinds) + std::popcount(notification_kinds) + std::popcount(rendering_kinds) + std::popcount(render_window_kinds) == std::popcount(all_kinds));

// --- [MODELS] --------------------------------------------------------------------------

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

    auto with_texts(const ON_wString& first, const ON_wString& second) && -> Event {
        values::Text_rows rows;
        const auto units = [](rasm_rhino_text text) static { return std::views::counted(text.units, static_cast<std::ptrdiff_t>(text.count)); };
        return std::move(*this).with_groups(&Event::text, units(rows.view(first)), units(rows.view(second)));
    }

    auto encode(rasm_rhino_event_kind kind, std::span<std::int32_t> layers = {}) const -> rasm_rhino_event {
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

class Subscription {
public:
    Subscription(const rasm_rhino_watch& watch, rasm_rhino_watch_callbacks callbacks, std::shared_ptr<const std::atomic<bool>> open)
        : kinds_{watch.kinds}, open_{std::move(open)}, registration_{std::in_place, callbacks}, headless_{watch.headless}, answers_{watch.answers} {}

    auto adopt() noexcept -> void {
        registration_->adopt();
        active_.store(true, std::memory_order_release);
    }

    auto release() noexcept -> void {
        active_.store(false, std::memory_order_release);
        const auto registration = std::exchange(registration_, std::nullopt);
    }

    auto receives(rasm_rhino_event_kind kind, rasm_rhino_headless_flags origin = rasm_rhino_headless_flags_none) const noexcept -> bool {
        return active() && (kinds_ & bit_for(kind)) != 0U && (std::to_underlying(origin) & ~std::to_underlying(headless_)) == 0U;
    }

private:
    friend class State;
    friend class Watcher;

    auto ask(const rasm_rhino_event& event) const -> std::expected<void, values::Rhino_error> {
        return registration_->ask(event).and_then([this] { return values::require(active(), values::Rhino_error::missing); });
    }

    auto active() const noexcept -> bool { return open_->load(std::memory_order_acquire) && active_.load(std::memory_order_acquire); }

    std::uint64_t kinds_;
    std::shared_ptr<const std::atomic<bool>> open_;
    std::optional<values::Registration<rasm_rhino_watch_callbacks>> registration_;
    rasm_rhino_headless_flags headless_;
    bool answers_;
    std::atomic<bool> active_{false};
};

class Watcher {
public:
    explicit Watcher(std::uint64_t covers) noexcept
        : covers_{covers} {}

    Watcher(Watcher&&) = delete("Rhino calls its watcher at its registered address");
    auto operator=(Watcher&&) -> Watcher& = delete("Rhino calls its watcher at its registered address");

    virtual ~Watcher();

    auto covers() const noexcept -> std::uint64_t { return covers_; }

    auto wanted() const noexcept -> std::uint64_t { return wanted_.load(std::memory_order_relaxed); }

    virtual auto attach() -> std::expected<void, values::Rhino_error> = 0;

    virtual auto detach() -> void = 0;

    virtual auto enable(bool on) -> void = 0;

    auto subscribe(const std::shared_ptr<Subscription>& subscription) -> void;

protected:
    auto interested(rasm_rhino_event_kind kind) const -> bool;

    template <std::invocable Make>
    auto deliver(rasm_rhino_event_kind kind, Make make) const -> void {
        values::contain([&] {
            const values::Protected_region region;
            const auto listeners = receiving(kind);
            auto payload = listeners ? std::optional<Event>{std::invoke(make)} : std::nullopt;
            std::ranges::for_each(payload, [&](Event& event) { deliver_to(listeners, kind, std::move(event)); });
        });
    }

    auto ask(rasm_rhino_event_kind kind, std::span<const std::int32_t> layers, const Event& event) const -> std::optional<std::vector<std::int32_t>>;

private:
    friend class State;

    struct Listeners {
        std::vector<std::shared_ptr<Subscription>> rows;
        std::uint64_t kinds;
    };

    enum class Audience : std::uint8_t { all, answering, posted };

    struct Notice;
    class Posted_events;

    auto listeners() const noexcept -> std::shared_ptr<const Listeners> {
        return gate_.run([this] noexcept { return listeners_; });
    }

    auto receiving(rasm_rhino_event_kind kind) const -> std::shared_ptr<const Listeners>;

    auto listeners_with(const std::shared_ptr<Subscription>& subscription) const -> std::shared_ptr<const Listeners>;

    auto publish(std::shared_ptr<const Listeners> listeners) noexcept -> void;

    auto drop_released() noexcept -> void;

    static auto recipients(const Listeners& listeners [[clang::lifetimebound]], rasm_rhino_event_kind kind, rasm_rhino_headless_flags origin, Audience audience);

    static auto deliver_to(const std::shared_ptr<const Listeners>& listeners, rasm_rhino_event_kind kind, Event event) -> void;

    std::uint64_t covers_;
    std::atomic<std::uint64_t> wanted_{0U};
    std::shared_ptr<const Listeners> listeners_{};
    values::Unfair_lock gate_;
};

template <typename Sdk>
class Sdk_watcher : public Sdk, public Watcher {
public:
    template <typename... Arguments>
    explicit Sdk_watcher(std::uint64_t covers, const Arguments&... arguments)
        : Sdk(arguments...), Watcher{covers} {}

    auto attach() -> std::expected<void, values::Rhino_error> override {
        this->Enable(true);
        const bool accepted = this->IsEnabled();
        this->Enable(false);
        return values::require(accepted, values::Rhino_error::declined);
    }

    auto detach() -> void override {}

    auto enable(bool on) -> void override { this->Enable(on); }
};

class Continuous_loop {
public:
    static auto begin() -> std::expected<std::unique_ptr<Continuous_loop>, values::Rhino_error>;

    Continuous_loop(Continuous_loop&&) = delete("a process count holds each live loop");
    auto operator=(Continuous_loop&&) -> Continuous_loop& = delete("a process count holds each live loop");

    ~Continuous_loop();

private:
    Continuous_loop() = default;

    static inline constinit std::uint32_t live{0U};
};

class State {
public:
    static constexpr std::uint32_t pool_count{2U};

    State(const ON_UUID& product, std::uint32_t first_pool);

    State(State&&) = delete("the state owns its SDK watchers and subscription handles");
    auto operator=(State&&) -> State& = delete("the state owns its SDK watchers and subscription handles");

    ~State();

    auto watch(const rasm_rhino_watch& watch, rasm_rhino_watch_callbacks callbacks) -> std::expected<rasm_rhino_handle, values::Rhino_error>;

    auto continue_main_loop() -> std::expected<rasm_rhino_handle, values::Rhino_error>;

    auto release(rasm_rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error>;

    auto close() noexcept -> void;

private:
    struct Source final : values::Protected_region::Retire_node {
        Source(std::unique_ptr<Watcher> attached, const ON_UUID& watched) noexcept;
        ~Source();

        std::unique_ptr<Watcher> watcher;
        ON_UUID subject;
    };

    auto targets(const rasm_rhino_watch& watch) -> std::expected<std::vector<std::shared_ptr<Source>>, values::Rhino_error>;

    auto retire_idle_windows() noexcept -> void;

    std::shared_ptr<std::atomic<bool>> open_;
    data::handles::Pool<std::shared_ptr<Subscription>, rasm_rhino_handle, values::Rhino_error> subscriptions_;
    data::handles::Pool<std::unique_ptr<Continuous_loop>, rasm_rhino_handle, values::Rhino_error> loops_;
    std::vector<std::shared_ptr<Source>> sources_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto origin_of(std::uint32_t document) -> rasm_rhino_headless_flags;

auto application_watcher() -> std::unique_ptr<Watcher>;

auto notification_watchers(const ON_UUID& product) -> std::vector<std::unique_ptr<Watcher>>;

auto rendering_watcher() -> std::unique_ptr<Watcher>;

auto render_window_watcher(const ON_UUID& subject) -> std::unique_ptr<Watcher>;

}
