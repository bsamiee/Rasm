#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <boost/scope/scope_exit.hpp>
#include <dispatch/dispatch.h>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <atomic>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "rhino/core/callbacks.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/main_thread.hpp"
#include "rhino/core/status.hpp"
#include "rhino/events/events.h"
#include "rhino/events/state.hpp"
#include "rhino/events/watcher.hpp"

namespace rasm::rhino::events {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto kinds = magic_enum::enum_values<rasm_rhino_event_kind>();
constexpr auto all_kinds = std::ranges::fold_left(kinds, std::uint64_t{}, [](std::uint64_t bits, rasm_rhino_event_kind kind) static { return bits | bit_for(kind); });
static_assert(std::ssize(kinds) == std::popcount(all_kinds));

// --- [OPERATIONS] ----------------------------------------------------------------------

auto factory_for(rasm_rhino_event_kind kind) -> std::optional<Watcher_factory> {
    return classic_factory(kind).or_else([kind] { return notification_factory(kind); }).or_else([kind] { return rdk_factory(kind); });
}

}

// --- [SERVICES] ------------------------------------------------------------------------

auto Subscription::ask(const rasm_rhino_event& event) const -> std::expected<void, Refusal> {
    return require(active(), Refusal::missing)
        .and_then([&] {
            const auto pin = *registration_;
            return pin.ask(event);
        })
        .and_then([this] { return require(active(), Refusal::missing); });
}

auto Subscription::notify(const rasm_rhino_event& event) const -> void {
    const auto held = active() ? borrowed(std::addressof(*registration_)) : std::nullopt;
    std::ranges::for_each(held, [&](const auto& registration) { registration.notify(event); });
}

Watcher::~Watcher() = default;

auto Watcher::snapshot_with(const std::shared_ptr<Subscription>& subscription) const -> std::shared_ptr<const Listeners> {
    const std::unique_lock lock{listeners_mutex_};
    const auto existing = listeners_ ? std::span{listeners_->rows} : std::span<const std::weak_ptr<Subscription>>{};
    Listeners next{.kinds = subscription->kinds_, .rows = {}};
    next.rows.reserve(existing.size() + 1U);
    auto active = existing | std::views::transform([](const auto& weak) static {
        const auto held = weak.lock();
        return held && held->active() ? std::optional{held} : std::nullopt;
    }) | std::views::join;
    next = std::ranges::fold_left(active, std::move(next), [](Listeners current, const std::shared_ptr<Subscription>& adding) static {
        current.rows.emplace_back(adding);
        current.kinds |= adding->kinds_;
        return current;
    });
    next.rows.emplace_back(subscription);
    return std::make_shared<const Listeners>(std::move(next));
}

auto Watcher::publish(std::shared_ptr<const Listeners> listeners) -> void {
    const std::unique_lock lock{listeners_mutex_};
    listeners_ = std::move(listeners);
}

auto Watcher::subscribe(const std::shared_ptr<Subscription>& subscription) -> void { publish(snapshot_with(subscription)); }

auto Watcher::has_subscriptions() const -> bool {
    const std::unique_lock lock{listeners_mutex_};
    return listeners_ && std::ranges::any_of(listeners_->rows, [](const auto& weak) static {
        const auto subscription = weak.lock();
        return subscription && subscription->active();
    });
}

auto Watcher::interested_snapshot(rasm_rhino_event_kind kind) const -> std::shared_ptr<const Listeners> {
    auto listeners = [&] {
        const std::unique_lock lock{listeners_mutex_};
        return listeners_;
    }();
    return listeners && (listeners->kinds & bit_for(kind)) != 0U
                   && std::ranges::any_of(listeners->rows,
                       [kind](const auto& weak) {
                           const auto subscription = weak.lock();
                           return subscription && subscription->receives(kind);
                       })
               ? std::move(listeners)
               : nullptr;
}

auto Watcher::interested(rasm_rhino_event_kind kind) const -> bool { return interested_snapshot(kind) != nullptr; }

auto Watcher::receives(const std::shared_ptr<Subscription>& subscription, rasm_rhino_event_kind kind, Audience audience) noexcept -> bool {
    return subscription && subscription->receives(kind) && (audience == Audience::all || subscription->inline_delivery() == (audience == Audience::observers));
}

auto Watcher::recipients(const Listeners& listeners [[clang::lifetimebound]], rasm_rhino_event_kind kind, Audience audience) {
    return listeners.rows | std::views::transform([kind, audience](const auto& weak) {
        auto subscription = weak.lock();
        return receives(subscription, kind, audience) ? std::optional{std::move(subscription)} : std::nullopt;
    }) | std::views::join;
}

struct Watcher::Notice {
    std::shared_ptr<const Listeners> listeners;
    Event event;
    rasm_rhino_event_kind kind;
    Audience audience;
    Notice* _Nullable next{};

    auto send(Audience to) const -> void {
        const auto encoded = event.encode(kind);
        std::ranges::for_each(recipients(*listeners, kind, to), [&](const std::shared_ptr<Subscription>& subscription) { contain([&] { subscription->notify(encoded); }); });
    }
};

class Watcher::Posted_events {
public:
    static auto in_host_callback() noexcept -> bool { return active_callback; }

    template <std::invocable Work>
    static auto synchronous(Work work) {
        const Protected_region region;
        const auto restore = boost::scope::make_scope_exit([prior = std::exchange(active_callback, true)] noexcept {
            active_callback = prior;
            queue.gate_.run([] { queue.schedule_when(Phase::blocked); });
        });
        return std::invoke(work);
    }

    static auto observe(Notice&& notice) -> void {
        const auto receives_posted = [kind = notice.kind](const auto& weak) { return receives(weak.lock(), kind, Audience::subscribers); };
        notice.audience = Audience::subscribers;
        auto posted = std::ranges::any_of(notice.listeners->rows, receives_posted) ? contain(nullptr, [&] { return std::make_unique<Notice>(std::move(notice)); }) : nullptr;
        const auto& raised = posted ? *posted : notice;
        synchronous([&] {
            // The main queue cannot consume the notice until the synchronous observers return.
            std::ranges::for_each(borrowed(posted.get()), [&](const Notice&) { enqueue(std::move(posted)); });
            raised.send(Audience::observers);
        });
    }

    static auto enqueue(std::unique_ptr<Notice> notice) noexcept -> void {
        queue.gate_.run([&] {
            queue.pending_.push(std::move(notice));
            queue.schedule_when(Phase::idle);
        });
    }

private:
    enum class Phase : std::uint8_t {
        idle,
        scheduled,
        blocked,
        draining,
    };

    struct Pending {
        Notice* _Nullable first{};
        Notice* _Nullable last{};
        std::size_t count{};

        auto push(std::unique_ptr<Notice> notice) noexcept -> void {
            Notice*& tail = last == nullptr ? first : last->next;
            tail = notice.release();
            last = tail == nullptr ? last : tail;
            count += tail == nullptr ? 0U : 1U;
        }

        auto pop() noexcept -> std::unique_ptr<Notice> {
            auto taken = std::unique_ptr<Notice>{std::exchange(first, first->next)};
            last = first == nullptr ? nullptr : last;
            --count;
            return taken;
        }
    };

    auto schedule_when(Phase previous) noexcept -> void {
        const auto next = phase_ == previous && pending_.count != 0U && (previous != Phase::blocked || !active_callback) ? Phase::scheduled : phase_;
        const auto scheduled = next != phase_ ? borrowed(this) : std::nullopt;
        phase_ = next;
        std::ranges::for_each(scheduled,
            [](Posted_events& posted) static { dispatch_async_f(dispatch_get_main_queue(), &posted, [](void* _Nullable context) static noexcept { static_cast<Posted_events*>(context)->drain(); }); });
    }

    auto drain() noexcept -> void {
        auto batch = gate_.run([this] {
            phase_ = active_callback ? Phase::blocked : Phase::draining;
            return phase_ == Phase::draining ? std::exchange(pending_, {}) : Pending{};
        });
        std::ranges::for_each(std::views::iota(std::size_t{}, batch.count), [&](std::size_t) {
            const auto notice = batch.pop();
            contain([&] { notice->send(notice->audience); });
        });
        gate_.run([this] {
            phase_ = phase_ == Phase::draining ? Phase::idle : phase_;
            schedule_when(Phase::idle);
        });
    }

    Pending pending_{};
    Event_gate gate_;
    Phase phase_{Phase::idle};

    static constinit Posted_events queue;
    static inline constinit thread_local bool active_callback{false};
};

constinit Watcher::Posted_events Watcher::Posted_events::queue{};

auto Watcher::deliver_to(const std::shared_ptr<const Listeners>& listeners, rasm_rhino_event_kind kind, Event event, Delivery mode) -> void {
    const bool inline_observers = mode == Delivery::inline_observers && on_rhino_main_thread();
    Notice notice{.listeners = listeners, .event = std::move(event), .kind = kind, .audience = Audience::all};
    inline_observers ? Posted_events::observe(std::move(notice)) : Posted_events::enqueue(std::make_unique<Notice>(std::move(notice)));
}

auto Watcher::ask(rasm_rhino_event_kind kind, std::span<std::int32_t> layers, const Event& event) const -> bool {
    const auto listeners = on_rhino_main_thread() ? interested_snapshot(kind) : nullptr;
    const auto unchanged = [](std::int32_t original, std::int32_t offered) static { return offered == original ? original : -1; };
    const auto vote = [&](std::span<std::int32_t> staged, const Subscription& subscription) {
        return contain(false, [&] {
            std::ranges::copy(layers, staged.begin());
            return subscription.ask(event.encode(kind, staged)).transform([&] { std::ranges::transform(layers, staged, layers.begin(), unchanged); }).has_value();
        });
    };
    return listeners ? Posted_events::synchronous([&] {
        std::vector<std::int32_t> staged(layers.size());
        return std::ranges::fold_left(recipients(*listeners, kind, Audience::all), false, [&](bool answered, const std::shared_ptr<Subscription>& subscription) {
            const bool accepted = vote(staged, *subscription);
            return answered || accepted;
        });
    })
                     : false;
}

State::State(const ON_UUID& product, std::uint32_t serial)
    : product_{product}, open_{std::make_shared<std::atomic<bool>>(true)}, subscriptions_{serial} {}

State::~State() {
    close();
    std::ranges::for_each(subscriptions_.entries(), [](const auto& entry) static {
        const auto subscription = entry.value.get();
        subscription->release();
    });
}

auto State::close() noexcept -> void { open_->store(false, std::memory_order_release); }

struct State::Attachment {
    std::shared_ptr<Source> source;
    std::shared_ptr<const Watcher::Listeners> listeners;
    bool created;
};

auto State::watch(std::uint64_t selected, rasm_rhino_headless_flags headless, const ON_UUID& subject, rasm_rhino_event_watcher_callbacks callbacks) -> std::expected<rasm_rhino_handle, Refusal> {
    const bool valid_subject = ON_UuidIsNil(subject) ? (selected & render_window_kinds) == 0U : (selected & ~render_window_kinds) == 0U;
    return all(require(selected != 0U && (selected & ~all_kinds) == 0U && valid_subject, Refusal::invalid),
        flag_set_of(headless),
        require(on_rhino_main_thread(), Refusal::declined),
        require_callbacks(callbacks))
        .and_then([this] { return all(require(!staging_, Refusal::declined), require(open_->load(std::memory_order_acquire), Refusal::missing)); })
        .and_then([&] { return install({.product = product_, .subject = subject, .headless = headless}, std::make_shared<Subscription>(selected, callbacks, open_)); });
}

auto State::install(const Watch& watch, std::shared_ptr<Subscription> subscription) -> std::expected<rasm_rhino_handle, Refusal> {
    const Protected_region region;
    staging_ = true;
    const auto reset = boost::scope::make_scope_exit([this] noexcept {
        staging_ = false;
        retire_idle_windows();
    });
    const auto publish = [](Attachment& target) static { target.source->watcher->publish(std::move(target.listeners)); };
    return stage(watch, subscription).and_then([&](std::vector<Attachment> attachments) {
        return require(open_->load(std::memory_order_acquire), Refusal::missing)
            .and_then([&] { return subscriptions_.add([&](rasm_rhino_handle) { return subscription; }); })
            .transform([&](rasm_rhino_handle handle) {
                subscription->adopt();
                sources_.append_range(attachments | std::views::filter(&Attachment::created) | std::views::transform(&Attachment::source));
                std::ranges::for_each(attachments, publish);
                return handle;
            });
    });
}

State::Source::Source(std::shared_ptr<Watcher> started, std::uint64_t covered)
    : watcher{std::move(started)}, kinds{covered} {}

State::Source::~Source() {
    contain([this] { watcher->disable(); });
}

auto State::attach(const Watch& watch, Watcher_factory factory, const std::shared_ptr<Subscription>& subscription) -> std::expected<Attachment, Refusal> {
    const auto existing = std::ranges::find_if(sources_, [&](const std::shared_ptr<Source>& source) { return source->kinds == factory.kinds && source->watcher->configuration() == watch; });
    return existing != sources_.end()
               ? std::expected<Attachment, Refusal>{Attachment{.source = *existing, .listeners = (*existing)->watcher->snapshot_with(subscription), .created = false}}
               : require(!Watcher::Posted_events::in_host_callback(), Refusal::declined).and_then([&] {
                     const auto source = std::make_shared<Source>(factory.make(watch), factory.kinds);
                     return source->watcher->enable().transform([&] { return Attachment{.source = source, .listeners = source->watcher->snapshot_with(subscription), .created = true}; });
                 });
}

auto State::stage(const Watch& watch, const std::shared_ptr<Subscription>& subscription) -> std::expected<std::vector<Attachment>, Refusal> {
    const auto selected = subscription->kinds_;
    auto factories = kinds | std::views::transform([selected](rasm_rhino_event_kind kind) -> std::optional<Watcher_factory> {
        const auto bit = bit_for(kind);
        const auto found = (selected & bit) != 0U ? factory_for(kind) : std::nullopt;
        return found && std::countr_zero(found->kinds & selected) == std::countr_zero(bit) ? found : std::nullopt;
    }) | std::views::join;
    auto attachments = std::ranges::fold_left(factories, std::expected<std::vector<Attachment>, Refusal>{}, [&](auto planned, const Watcher_factory& factory) {
        return std::move(planned).and_then([&](std::vector<Attachment>&& held) {
            return attach(watch, factory, subscription).transform([&](Attachment attachment) {
                held.push_back(std::move(attachment));
                return std::move(held);
            });
        });
    });
    return std::move(attachments).and_then([this, selected](std::vector<Attachment>&& held) -> std::expected<std::vector<Attachment>, Refusal> {
        const auto covered = std::ranges::fold_left(held, std::uint64_t{}, [](std::uint64_t mask, const Attachment& target) static { return mask | target.source->kinds; });
        return require((selected & ~covered) == 0U, Refusal::invalid).transform([&] {
            sources_.reserve(sources_.size() + static_cast<std::size_t>(std::ranges::count_if(held, &Attachment::created)));
            return std::move(held);
        });
    });
}

auto State::retire_idle_windows() noexcept -> void {
    const Protected_region region;
    const auto idle =
        std::ranges::partition(sources_, [](const std::shared_ptr<Source>& source) static { return ON_UuidIsNil(source->watcher->configuration().subject) || source->watcher->has_subscriptions(); });
    std::ranges::for_each(idle, [](const std::shared_ptr<Source>& source) static { Protected_region::end(source); });
    sources_.erase(idle.begin(), idle.end());
}

auto State::release(rasm_rhino_handle handle) noexcept -> std::expected<void, Refusal> {
    return handle.pool != subscriptions_.serial() ? std::expected<void, Refusal>{std::unexpect, Refusal::mismatched} : require(on_rhino_main_thread(), Refusal::declined).and_then([&] {
        return subscriptions_.take(handle).transform([this](const std::shared_ptr<Subscription>& subscription) noexcept {
            subscription->release();
            std::ranges::for_each(staging_ || (subscription->kinds_ & render_window_kinds) == 0U ? std::nullopt : std::optional{this}, &State::retire_idle_windows);
        });
    });
}

}
