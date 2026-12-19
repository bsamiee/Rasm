#include "rhino/events/watchers.hpp"

#include <dispatch/dispatch.h>

#include <algorithm>
#include <atomic>
#include <bit>
#include <cstdint>
#include <deque>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/events/events.h"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/registrations.hpp"

namespace rhino::events {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto callback_kinds = bit_for(rhino_event_kind_before_post_read_view_update)
                                | bits_between(rhino_event_kind_display_update_begin, rhino_event_kind_display_update_ended)
                                | bits_between(rhino_event_kind_content_blossom_begin, rhino_event_kind_content_blossom_end)
                                | bits_between(rhino_event_kind_factory_deleting, rhino_event_kind_factory_deleted);

// --- [OPERATIONS] ----------------------------------------------------------------------

auto origin_of(const Event& event) -> rhino_headless_flags {
    const bool headless = event.headless_document ? *event.headless_document
                                                  : event.document != CRhinoDoc::NullRuntimeSerialNumber && values::document_of(event.document).transform(&CRhinoDoc::IsHeadless).value_or(true);
    return static_cast<rhino_headless_flags>(
        (RhinoApp().IsHeadless() ? rhino_headless_flags_application : rhino_headless_flags_none) | (headless ? rhino_headless_flags_documents : rhino_headless_flags_none));
}

}

// --- [SERVICES] ------------------------------------------------------------------------

class Subscription {
public:
    Subscription(const rhino_watch& watch, rhino_watch_callbacks callbacks, std::shared_ptr<const std::atomic<bool>> open)
        : kinds_{watch.kinds}, open_{std::move(open)}, registration_{std::in_place, callbacks}, headless_{watch.headless}, inline_{watch.answers} {}

    auto adopt() noexcept -> void {
        registration_->adopt();
        active_.store(true, std::memory_order_release);
    }

    auto release() noexcept -> void {
        active_.store(false, std::memory_order_release);
        registration_.reset();
    }

    auto active() const noexcept -> bool { return open_->load(std::memory_order_acquire) && active_.load(std::memory_order_acquire); }

    auto kinds() const noexcept -> std::uint64_t { return active() ? kinds_ : 0U; }

    auto eligible(rhino_event_kind kind, rhino_headless_flags origin) const noexcept -> bool {
        return (kinds() & bit_for(kind)) != 0U && (std::to_underlying(origin) & ~std::to_underlying(headless_)) == 0U;
    }

    auto inline_delivery() const noexcept -> bool { return inline_; }

    auto notify(const rhino_event& event) const noexcept -> void {
        const auto current = registration();
        std::ranges::for_each(current, [&event](const auto& held) { held.notify(event); });
    }

    auto answer(const rhino_event& event, std::span<const std::int32_t> ballot) const noexcept -> std::optional<std::span<const std::int32_t>> {
        return registration().and_then([&](const auto& held) { return held.ask(event) && active() ? std::optional{ballot} : std::nullopt; });
    }

private:
    auto registration() const noexcept -> std::optional<const values::Registration<rhino_watch_callbacks>&> {
        return active() ? std::optional<const values::Registration<rhino_watch_callbacks>&>{*registration_} : std::nullopt;
    }

    std::uint64_t kinds_;
    std::shared_ptr<const std::atomic<bool>> open_;
    std::optional<values::Registration<rhino_watch_callbacks>> registration_;
    rhino_headless_flags headless_;
    bool inline_;
    std::atomic<bool> active_{false};
};

struct Watcher::Listeners {
    std::vector<std::shared_ptr<Subscription>> rows;

    auto kinds() const noexcept -> std::uint64_t { return std::ranges::fold_left(rows | std::views::transform(&Subscription::kinds), std::uint64_t{}, std::bit_or{}); }
};

Watcher::~Watcher() = default;

auto Watcher::receiving(rhino_event_kind kind) const -> std::shared_ptr<const Listeners> {
    return interested(kind) ? gate_.run([this] { return listeners_; }) : nullptr;
}

auto Watcher::including(const std::shared_ptr<Subscription>& subscription) const -> std::shared_ptr<const Listeners> {
    const auto current = gate_.run([this] { return listeners_; });
    const auto held = current ? std::span{current->rows} : std::span<const std::shared_ptr<Subscription>>{};
    std::vector<std::shared_ptr<Subscription>> rows;
    rows.reserve(held.size() + 1U);
    rows.append_range(held | std::views::filter(&Subscription::active));
    rows.push_back(subscription);
    return std::make_shared<const Listeners>(std::move(rows));
}

auto Watcher::publish(std::shared_ptr<const Listeners> listeners) noexcept -> void {
    gate_.run([&] noexcept {
        listeners_.swap(listeners);
        wanted_.store(listeners_->kinds(), std::memory_order_release);
    });
}

auto Watcher::prune() noexcept -> void {
    std::shared_ptr<const Listeners> inactive;
    const auto wanted = gate_.run([&] noexcept {
        const auto kinds = listeners_ ? listeners_->kinds() : 0U;
        inactive = kinds == 0U ? std::exchange(listeners_, nullptr) : nullptr;
        wanted_.store(kinds, std::memory_order_release);
        return kinds;
    });
    const auto enabled = attached_ ? std::optional{wanted != 0U || needed()} : std::nullopt;
    std::ranges::for_each(enabled, [this](bool value) noexcept { values::contain([&] { enable(value); }); });
}

auto Watcher::recipients(const Listeners& listeners [[clang::lifetimebound]], rhino_event_kind kind, rhino_headless_flags origin, Delivery delivery) {
    return listeners.rows | std::views::filter([=](const std::shared_ptr<Subscription>& row) {
        return row->eligible(kind, origin) && (delivery == Delivery::all || row->inline_delivery() == (delivery == Delivery::inline_only));
    });
}

struct Watcher::Notice {
    std::shared_ptr<const Listeners> listeners;
    Event event;
    rhino_event_kind kind;
    std::optional<rhino_headless_flags> origin;
    Delivery delivery;

    static auto send(const Listeners& listeners, const rhino_event& event, rhino_headless_flags origin, Delivery delivery) noexcept -> void {
        std::ranges::for_each(recipients(listeners, event.kind, origin, delivery), [&event](const auto& row) { row->notify(event); });
    }
};

class Watcher::Queue {
public:
    static auto in_host_callback() noexcept -> bool {
        auto& queue = instance();
        return queue.gate_.run([&queue] noexcept { return queue.inline_depth_ != 0U; });
    }

    static auto enter() noexcept -> void {
        auto& queue = instance();
        queue.gate_.run([&queue] noexcept { ++queue.inline_depth_; });
    }

    static auto leave() noexcept -> void {
        auto& queue = instance();
        queue.gate_.run([&queue] noexcept {
            --queue.inline_depth_;
            queue.schedule();
        });
    }

    static auto post(Notice notice) -> void {
        auto& queue = instance();
        queue.gate_.run([&] {
            queue.pending_.push_back(std::move(notice));
            queue.schedule();
        });
    }

    static auto send(Notice notice, rhino_headless_flags origin, bool post_first) -> void {
        const Callback callback;
        const auto enqueue = [&] {
            auto& queue = instance();
            return queue.gate_.run([&] { return std::cref(queue.pending_.emplace_back(std::move(notice))); });
        };
        const auto& held = (post_first ? values::contain(std::cref(notice), enqueue) : std::cref(notice)).get();
        Notice::send(*held.listeners, held.event.encode(held.kind), origin, Delivery::inline_only);
    }

private:
    static auto instance() noexcept -> Queue& {
        [[clang::no_destroy]] static Queue queue{};
        return queue;
    }

    auto schedule() noexcept -> void {
        const auto ready = !pending_.empty() && inline_depth_ == 0U && !scheduled_ ? std::optional{std::ref(*this)} : std::nullopt;
        std::ranges::for_each(ready, [](Queue& target) static noexcept {
            target.scheduled_ = true;
            dispatch_async_f(dispatch_get_main_queue(), &target, [](void* _Nullable context) static noexcept { static_cast<Queue*>(context)->drain(); });
        });
    }

    auto drain() noexcept -> void {
        const values::Protected_region region;
        const auto batch = gate_.run([this] noexcept { return inline_depth_ == 0U ? std::exchange(pending_, {}) : std::deque<Notice>{}; });
        std::ranges::for_each(batch, [](const Notice& notice) static {
            values::contain([&notice] {
                const auto origin = notice.origin ? *notice.origin : origin_of(notice.event);
                Notice::send(*notice.listeners, notice.event.encode(notice.kind), origin, notice.delivery);
            });
        });
        gate_.run([this] noexcept {
            scheduled_ = false;
            schedule();
        });
    }

    std::deque<Notice> pending_{};
    values::Unfair_lock gate_{};
    std::uint32_t inline_depth_{};
    bool scheduled_{};
};

Watcher::Callback::Callback() noexcept { Queue::enter(); }

Watcher::Callback::~Callback() noexcept { Queue::leave(); }

auto Watcher::ensure_attached() -> std::expected<void, values::Rhino_error> {
    return attached_ ? std::expected<void, values::Rhino_error>{}
                     : values::require(!Queue::in_host_callback(), values::Rhino_error::declined).and_then([this] { return attach(); }).transform([this] { attached_ = true; });
}

auto Watcher::deliver_to(const std::shared_ptr<const Listeners>& listeners, rhino_event_kind kind, Event event) -> void {
    const auto origin = values::on_main_thread() ? std::optional{origin_of(event)} : std::nullopt;
    const bool bracket = (callback_kinds & bit_for(kind)) != 0U;
    const auto inline_origin =
        origin.and_then([&](rhino_headless_flags source) { return bracket && !recipients(*listeners, kind, source, Delivery::inline_only).empty() ? std::optional{source} : std::nullopt; });
    const auto delivery = origin && bracket ? Delivery::posted_only : Delivery::all;
    const bool post = !origin || !recipients(*listeners, kind, *origin, delivery).empty();
    Notice notice{.listeners = listeners, .event = std::move(event), .kind = kind, .origin = origin, .delivery = delivery};
    const auto enqueue = [](Notice message, rhino_headless_flags, bool) static { Queue::post(std::move(message)); };
    const auto discard = [](Notice, rhino_headless_flags, bool) static {};
    const auto deliver = inline_origin ? Queue::send : post ? +enqueue : +discard;
    deliver(std::move(notice), inline_origin.value_or(rhino_headless_flags_none), post);
}

auto Watcher::vote(std::span<const std::int32_t> layers, const Event& event) -> std::optional<std::vector<std::int32_t>> {
    const values::Protected_region region;
    const auto held = values::on_main_thread() ? receiving(rhino_event_kind_delete_layer_check) : nullptr;
    const auto watcher = held ? weak_from_this().lock() : nullptr;
    return values::borrowed(watcher ? held.get() : nullptr).and_then([&](const Listeners& listeners) {
        const auto origin = origin_of(event);
        auto voters = recipients(listeners, rhino_event_kind_delete_layer_check, origin, Delivery::inline_only);
        const auto collect = [&] {
            const Callback callback;
            std::optional<std::vector<std::int32_t>> kept;
            std::vector<std::int32_t> ballot(layers.size());
            const auto offered = event.encode(rhino_event_kind_delete_layer_check, ballot);
            std::ranges::for_each(voters, [&](const auto& row) {
                std::ranges::copy(layers, ballot.begin());
                std::ranges::for_each(row->answer(offered, ballot), [&](std::span<const std::int32_t> changes) {
                    auto& retained = kept ? *kept : kept.emplace(std::from_range, layers);
                    std::ranges::transform(std::views::zip(layers, changes, retained), retained.begin(), [](const auto& positions) static {
                        const auto [original, vote, prior] = positions;
                        return vote == original ? prior : -1;
                    });
                });
            });
            return kept;
        };
        return voters.empty() ? std::nullopt : collect();
    });
}

class Watchers::Continuous_loop {
public:
    static auto acquire() -> std::expected<std::shared_ptr<Continuous_loop>, values::Rhino_error> {
        [[clang::no_destroy]] static constinit std::weak_ptr<Continuous_loop> current{};
        auto running = current.lock();
        const auto start = [&] {
            auto first = std::make_shared<Continuous_loop>();
            first->enabled_ = ::RhinoEnableContinuousMainLoop();
            return values::require(first->enabled_, values::Rhino_error::failed).transform([&] {
                current = first;
                return std::move(first);
            });
        };
        return running ? std::expected<std::shared_ptr<Continuous_loop>, values::Rhino_error>{std::move(running)} : start();
    }

    Continuous_loop() = default;
    Continuous_loop(const Continuous_loop&) = delete;
    auto operator=(const Continuous_loop&) -> Continuous_loop& = delete;
    Continuous_loop(Continuous_loop&&) = delete("each hold shares the process's one continuous loop");
    auto operator=(Continuous_loop&&) -> Continuous_loop& = delete("each hold shares the process's one continuous loop");

    ~Continuous_loop() noexcept {
        constexpr auto disable = [] static noexcept { values::contain([] static { ::RhinoDisableContinuousMainLoop(); }); };
        constexpr auto quiet = [] static noexcept {};
        (enabled_ ? disable : quiet)();
    }

private:
    bool enabled_{false};
};

Watchers::Watchers(const ON_UUID& product, std::uint32_t first_pool)
    : open_{std::make_shared<std::atomic<bool>>(true)}, subscriptions_{first_pool}, loops_{first_pool + 1U}, sources_{notification_watchers(product)} {
    sources_.push_back(application());
    sources_.push_back(rendering_watcher());
}

auto Watchers::Binding::release() noexcept -> void {
    const values::Protected_region region;
    subscription->release();
    std::ranges::for_each(sources, [](auto& source) static {
        source->prune();
        values::Protected_region::end(std::move(source));
    });
}

Watchers::~Watchers() {
    close();
    std::ranges::for_each(subscriptions_.entries() | std::views::values, &Binding::release);
    std::ranges::for_each(sources_, [](auto& source) static { values::Protected_region::end(std::move(source)); });
}

auto Watchers::close() noexcept -> void { open_->store(false, std::memory_order_release); }

auto Watchers::targets(const rhino_watch& watch, const ON_UUID& subject) -> std::expected<std::vector<std::shared_ptr<Watcher>>, values::Rhino_error> {
    const auto use_existing = [&] {
        auto held = sources_ | std::views::filter([&](const auto& source) { return (source->covers_ & watch.kinds) != 0U; }) | std::ranges::to<std::vector>();
        const auto covered = std::ranges::fold_left(held | std::views::transform([](const auto& source) static { return source->covers_; }), std::uint64_t{}, std::bit_or{});
        return values::require((watch.kinds & ~covered) == 0U, values::Rhino_error::declined)
            .and_then([&] { return values::each(held, [](const auto& source) static { return source->ensure_attached(); }); })
            .transform([&held] { return std::move(held); });
    };
    const auto use_window = [&] {
        return render_window_watcher(subject).and_then(
            [](std::shared_ptr<Watcher>&& source) static { return source->ensure_attached().transform([&source] { return std::vector{std::move(source)}; }); });
    };
    return ON_UuidIsNil(subject) ? use_existing() : use_window();
}

auto Watchers::watch(const rhino_watch& watch, rhino_watch_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error> {
    const auto subject = std::bit_cast<ON_UUID>(watch.subject);
    const auto allowed = ON_UuidIsNil(subject) ? all_kinds & ~render_window_kinds : render_window_kinds;
    const bool answered = watch.answers || (watch.kinds & bit_for(rhino_event_kind_delete_layer_check)) == 0U;
    return values::all(values::require(watch.kinds != 0U && (watch.kinds & ~allowed) == 0U && answered, values::Rhino_error::invalid),
        values::flag_set_of(watch.headless),
        values::require_main_thread(),
        values::require_callbacks(callbacks),
        values::require(open_->load(std::memory_order_acquire), values::Rhino_error::missing))
        .and_then([&] { return targets(watch, subject); })
        .and_then([&](const std::vector<std::shared_ptr<Watcher>>& held) {
            auto subscription = std::make_shared<Subscription>(watch, callbacks, open_);
            const auto prepared = held | std::views::transform([&](const auto& source) { return source->including(subscription); }) | std::ranges::to<std::vector>();
            return values::require(open_->load(std::memory_order_acquire), values::Rhino_error::missing)
                .and_then([&] { return subscriptions_.emplace(Binding{.subscription = subscription, .sources = held}); })
                .transform([&](rhino_handle handle) {
                    subscription->adopt();
                    std::ranges::for_each(std::views::zip(held, prepared), [](const auto& target) static {
                        const auto& [source, listeners] = target;
                        source->publish(listeners);
                    });
                    std::ranges::for_each(held, [](const auto& source) static { values::contain([&] { source->enable(true); }); });
                    return handle;
                });
        });
}

auto Watchers::continue_main_loop() -> std::expected<rhino_handle, values::Rhino_error> {
    return values::all(values::require_main_thread(), values::require(open_->load(std::memory_order_acquire), values::Rhino_error::missing)).and_then([this] {
        return loops_.add([](rhino_handle) static { return Continuous_loop::acquire(); });
    });
}

auto Watchers::release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> {
    const bool looping = handle.pool == loops_.serial();
    return values::all(values::require(looping || handle.pool == subscriptions_.serial(), values::Rhino_error::mismatched), values::require_main_thread()).and_then([&] {
        return looping ? loops_.remove(handle) : subscriptions_.take(handle).transform(&Binding::release);
    });
}

}
