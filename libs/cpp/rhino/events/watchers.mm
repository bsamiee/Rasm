#include "rhino/events/watchers.hpp"

#include <boost/scope/scope_exit.hpp>
#include <dispatch/dispatch.h>

#include <algorithm>
#include <atomic>
#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/events/events.h"
#include "rhino/values/boundary.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/records.h"
#include "rhino/values/registrations.hpp"
#include "rhino/values/retirement.hpp"

namespace rhino::events {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto callback_kinds = bit_for(rhino_event_kind_before_post_read_view_update)
                                | bits_between(rhino_event_kind_display_update_begin, rhino_event_kind_display_update_ended)
                                | bits_between(rhino_event_kind_content_blossom_begin, rhino_event_kind_content_blossom_end)
                                | bits_between(rhino_event_kind_factory_deleting, rhino_event_kind_factory_deleted);

// --- [OPERATIONS] ----------------------------------------------------------------------

auto origin_of(std::uint32_t document) -> rhino_headless_flags {
    const bool headless = values::document_of(document).transform(&CRhinoDoc::IsHeadless).value_or(false);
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
        values::unpooled_catch([](rhino_status) static noexcept {}, [&] { registration_->notify(event); });
    }

    auto answer(const rhino_event& event) const noexcept -> bool {
        return values::contain(false, [&] { return registration_->ask(event).has_value() && active(); });
    }

private:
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
    values::contain([&] { enable(wanted != 0U); });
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
    rhino_headless_flags origin;
    Delivery delivery;

    static auto send(const Listeners& listeners, const rhino_event& event, rhino_headless_flags origin, Delivery delivery) noexcept -> void {
        std::ranges::for_each(recipients(listeners, event.kind, origin, delivery), [&event](const auto& row) { row->notify(event); });
    }
};

class Watcher::Queue {
public:
    static auto in_host_callback() noexcept -> bool {
        return queue.gate_.run([] noexcept { return queue.inline_; });
    }

    template <std::invocable Work>
    static auto synchronous(Work work) {
        const values::Protected_region region;
        const auto prior = queue.gate_.run([] noexcept { return std::exchange(queue.inline_, true); });
        const auto restore = boost::scope::make_scope_exit([prior] noexcept {
            queue.gate_.run([prior] noexcept {
                queue.inline_ = prior;
                queue.schedule();
            });
        });
        return std::invoke(work);
    }

    static auto post(const std::shared_ptr<const Notice>& notice) noexcept -> void {
        values::contain([&] {
            queue.gate_.run([&] {
                queue.pending_.push_back(notice);
                queue.schedule();
            });
        });
    }

private:
    auto schedule() noexcept -> void {
        constexpr auto enqueue = [](Queue& target) static noexcept {
            dispatch_async_f(dispatch_get_main_queue(), &target, [](void* _Nullable context) static noexcept { static_cast<Queue*>(context)->drain(); });
        };
        constexpr auto quiet = [](Queue&) static noexcept {};
        (!pending_.empty() && !inline_ && !std::exchange(scheduled_, true) ? enqueue : quiet)(*this);
    }

    auto drain() noexcept -> void {
        const values::Protected_region region;
        const auto batch = gate_.run([this] noexcept { return inline_ ? std::vector<std::shared_ptr<const Notice>>{} : std::exchange(pending_, {}); });
        std::ranges::for_each(batch, [](const auto& notice) static {
            @autoreleasepool {
                Notice::send(*notice->listeners, notice->event.encode(notice->kind), notice->origin, notice->delivery);
            }
        });
        gate_.run([this] noexcept {
            scheduled_ = false;
            schedule();
        });
    }

    std::vector<std::shared_ptr<const Notice>> pending_{};
    values::Unfair_lock gate_;
    bool scheduled_{};
    bool inline_{};

    [[clang::no_destroy]] static constinit Queue queue;
};

constinit Watcher::Queue Watcher::Queue::queue{};

auto Watcher::deliver_to(const std::shared_ptr<const Listeners>& listeners, rhino_event_kind kind, Event event) -> void {
    const auto origin = origin_of(event.document);
    const auto enqueue = [&](Event payload, Delivery delivery) {
        const auto post_notice = [&] {
            const auto notice = values::contain(std::shared_ptr<const Notice>{}, [&] { return std::make_shared<const Notice>(listeners, std::move(payload), kind, origin, delivery); });
            constexpr auto skip = [](const std::shared_ptr<const Notice>&) static noexcept {};
            (notice != nullptr ? Queue::post : skip)(notice);
        };
        constexpr auto quiet = [] static noexcept {};
        recipients(*listeners, kind, origin, delivery).empty() ? quiet() : post_notice();
    };
    const auto deliver_inline = [&] {
        const auto copy_and_post = [&] { enqueue(event, Delivery::posted_only); };
        constexpr auto quiet = [] static noexcept {};
        recipients(*listeners, kind, origin, Delivery::posted_only).empty() ? quiet() : copy_and_post();
        Queue::synchronous([&] { Notice::send(*listeners, event.encode(kind), origin, Delivery::inline_only); });
    };
    const auto deliver_posted = [&] { enqueue(std::move(event), Delivery::all); };
    (callback_kinds & bit_for(kind)) != 0U && values::on_main_thread() ? deliver_inline() : deliver_posted();
}

auto Watcher::vote(std::span<const std::int32_t> layers, const Event& event) -> std::optional<std::vector<std::int32_t>> {
    const values::Protected_region region;
    constexpr auto kind = rhino_event_kind_delete_layer_check;
    const auto held = values::on_main_thread() ? receiving(kind) : nullptr;
    const auto watcher = held ? weak_from_this().lock() : nullptr;
    return values::borrowed(watcher ? held.get() : nullptr).and_then([&](const Listeners& listeners) {
        const auto origin = origin_of(event.document);
        return Queue::synchronous([&] {
            std::vector<std::int32_t> kept{std::from_range, layers};
            std::vector<std::int32_t> ballot(layers.size());
            const auto offered = event.encode(kind, ballot);
            bool answered{};
            std::ranges::for_each(recipients(listeners, kind, origin, Delivery::inline_only), [&](const auto& row) {
                std::ranges::copy(layers, ballot.begin());
                const auto apply = [&] {
                    answered = true;
                    std::ranges::transform(std::views::zip(layers, ballot, kept), kept.begin(), [](const auto& positions) static {
                        const auto [original, vote, retained] = positions;
                        return vote == original ? retained : -1;
                    });
                };
                constexpr auto skip = [] static noexcept {};
                row->answer(offered) ? apply() : skip();
            });
            return answered ? std::optional{std::move(kept)} : std::nullopt;
        });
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
    : open_{std::make_shared<std::atomic<bool>>(true)}, subscriptions_{first_pool}, loops_{first_pool + 1U} {
    [[clang::no_destroy]] static constinit std::weak_ptr<Watcher> application{};
    const auto add = [this](std::shared_ptr<Watcher> watcher) {
        const auto keep = [&] { sources_.push_back(std::move(watcher)); };
        constexpr auto drop = [] static noexcept {};
        watcher->attach() ? keep() : drop();
    };
    const auto shared = application.lock();
    const auto installed = shared ? sources_.emplace_back(shared) : [&] {
        auto watcher = application_watcher();
        return watcher->attach() ? sources_.emplace_back(std::move(watcher)) : std::shared_ptr<Watcher>{};
    }();
    application = installed;
    add(rendering_watcher());
    std::ranges::for_each(notification_watchers(product), add);
}

Watchers::~Watchers() {
    close();
    std::ranges::for_each(subscriptions_.entries() | std::views::values, [](const auto& subscription) static { subscription->release(); });
    std::ranges::for_each(sources_, [](auto& source) static {
        source->prune();
        values::Protected_region::end(std::move(source));
    });
}

auto Watchers::close() noexcept -> void { open_->store(false, std::memory_order_release); }

auto Watchers::targets(const rhino_watch& watch, const ON_UUID& subject) -> std::expected<std::vector<std::shared_ptr<Watcher>>, values::Rhino_error> {
    auto held = sources_ | std::views::filter([&](const auto& source) { return source->subject_ == subject && (source->covers_ & watch.kinds) != 0U; }) | std::ranges::to<std::vector>();
    const auto use_existing = [&] {
        const auto covered = std::ranges::fold_left(held | std::views::transform([](const auto& source) static { return source->covers_; }), std::uint64_t{}, std::bit_or{});
        return values::require((watch.kinds & ~covered) == 0U, values::Rhino_error::declined).transform([&held] { return std::move(held); });
    };
    const auto create_window = [&] {
        return values::require(!Watcher::Queue::in_host_callback(), values::Rhino_error::declined).and_then([&subject] {
            auto source = render_window_watcher(subject);
            return source->attach().transform([&] { return std::vector{std::move(source)}; });
        });
    };
    return ON_UuidIsNil(subject) || !held.empty() ? use_existing() : create_window();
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
            const auto created = !ON_UuidIsNil(subject) && !std::ranges::contains(sources_, held.front()) ? held.front() : nullptr;
            sources_.reserve(sources_.size() + (created ? 1U : 0U));
            return subscriptions_
                .add([&](rhino_handle) {
                    subscription->adopt();
                    return std::move(subscription);
                })
                .transform([&](rhino_handle handle) {
                    const auto record = [&] { sources_.push_back(created); };
                    constexpr auto skip = [] static noexcept {};
                    created ? record() : skip();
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
    return values::require_main_thread().and_then([this] { return loops_.add([](rhino_handle) static { return Continuous_loop::acquire(); }); });
}

auto Watchers::release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> {
    const bool looping = handle.pool == loops_.serial();
    return values::all(values::require(looping || handle.pool == subscriptions_.serial(), values::Rhino_error::mismatched), values::require_main_thread()).and_then([&] {
        return looping ? loops_.remove(handle) : subscriptions_.take(handle).transform([this](const std::shared_ptr<Subscription>& subscription) noexcept {
            const values::Protected_region region;
            subscription->release();
            std::ranges::for_each(sources_, [](const auto& source) static { source->prune(); });
            const auto idle = std::ranges::partition(sources_, [](const auto& source) static { return ON_UuidIsNil(source->subject_) || source->wanted_.load(std::memory_order_acquire) != 0U; });
            std::ranges::for_each(idle, [](const auto& source) static { values::Protected_region::end(source); });
            sources_.erase(idle.begin(), idle.end());
        });
    });
}

}
