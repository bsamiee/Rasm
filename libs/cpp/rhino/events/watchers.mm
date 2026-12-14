#include <boost/scope/scope_exit.hpp>
#include <dispatch/dispatch.h>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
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
#include "rhino/core/interop.hpp"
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

Watcher::~Watcher() = default;

auto Watcher::listeners_with(const std::shared_ptr<Subscription>& subscription) const -> std::shared_ptr<const Listeners> {
    const auto current = listeners();
    const auto held = current ? std::span{current->rows} : std::span<const std::shared_ptr<Subscription>>{};
    const std::array adding{subscription};
    std::vector<std::shared_ptr<Subscription>> rows;
    rows.reserve(held.size() + adding.size());
    rows.append_range(held | std::views::filter([](const auto& row) static { return row->active(); }));
    rows.append_range(adding);
    const auto covered = std::ranges::fold_left(rows, std::uint64_t{}, [](std::uint64_t bits, const auto& row) static { return bits | row->kinds_; });
    return std::make_shared<const Listeners>(std::move(rows), covered);
}

auto Watcher::publish(std::shared_ptr<const Listeners> listeners) noexcept -> void {
    gate_.run([&] noexcept {
        listeners_.swap(listeners);
        kinds_.store(listeners_->kinds, std::memory_order_relaxed);
    });
}

auto Watcher::subscribe(const std::shared_ptr<Subscription>& subscription) -> void { publish(listeners_with(subscription)); }

auto Watcher::drop_released() noexcept -> void {
    const auto current = listeners();
    const auto rows = current ? std::span{current->rows} : std::span<const std::shared_ptr<Subscription>>{};
    kinds_.store(std::ranges::fold_left(rows, std::uint64_t{}, [](std::uint64_t bits, const auto& row) static { return bits | (row->active() ? row->kinds_ : 0U); }), std::memory_order_relaxed);
}

auto Watcher::receiving(rasm_rhino_event_kind kind) const -> std::shared_ptr<const Listeners> {
    auto current = covers(kind) ? listeners() : nullptr;
    return current && std::ranges::any_of(current->rows, [kind](const auto& row) { return row->receives(kind); }) ? std::move(current) : nullptr;
}

auto Watcher::interested(rasm_rhino_event_kind kind) const -> bool { return receiving(kind) != nullptr; }

auto Watcher::recipients(const Listeners& listeners [[clang::lifetimebound]], rasm_rhino_event_kind kind, Audience audience) {
    return listeners.rows | std::views::filter([kind, audience](const std::shared_ptr<Subscription>& row) {
        return row->receives(kind) && (audience == Audience::all || row->inline_ == (audience == Audience::observers));
    });
}

struct Watcher::Notice {
    std::shared_ptr<const Listeners> listeners;
    Event event;
    rasm_rhino_event_kind kind;
    Audience audience;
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

    static auto send(const Listeners& listeners, const rasm_rhino_event& event, Audience audience) noexcept -> void {
        std::ranges::for_each(recipients(listeners, event.kind, audience),
            [&event](const std::shared_ptr<Subscription>& row) { unpooled_catch([](rasm_rhino_status) static noexcept {}, [&] { row->registration_->notify(event); }); });
    }

    static auto enqueue(Notice&& notice) -> void {
        queue.gate_.run([&] {
            queue.pending_.push_back(std::move(notice));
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

    auto schedule_when(Phase previous) noexcept -> void {
        const auto due = [previous](const Posted_events& posted) { return posted.phase_ == previous && !posted.pending_.empty() && (previous != Phase::blocked || !active_callback); };
        std::ranges::for_each(std::views::single(std::ref(*this)) | std::views::filter(due), [](Posted_events& posted) static {
            posted.phase_ = Phase::scheduled;
            dispatch_async_f(dispatch_get_main_queue(), &posted, [](void* _Nullable context) static noexcept { static_cast<Posted_events*>(context)->drain(); });
        });
    }

    auto drain() noexcept -> void {
        const Protected_region region;
        const auto batch = gate_.run([this] {
            phase_ = active_callback ? Phase::blocked : Phase::draining;
            return phase_ == Phase::draining ? std::exchange(pending_, {}) : std::vector<Notice>{};
        });
        std::ranges::for_each(batch, [](const Notice& notice) static {
            @autoreleasepool {
                send(*notice.listeners, notice.event.encode(notice.kind), notice.audience);
            }
        });
        gate_.run([this] {
            phase_ = phase_ == Phase::draining ? Phase::idle : phase_;
            schedule_when(Phase::idle);
        });
    }

    std::vector<Notice> pending_{};
    Unfair_lock gate_;
    Phase phase_{Phase::idle};

    [[clang::no_destroy]] static constinit Posted_events queue;
    static inline constinit thread_local bool active_callback{false};
};

constinit Watcher::Posted_events Watcher::Posted_events::queue{};

auto Watcher::deliver_to(const std::shared_ptr<const Listeners>& listeners, rasm_rhino_event_kind kind, Event event, Delivery mode) -> void {
    const bool observed = mode == Delivery::inline_observers && on_rhino_main_thread();
    const auto audience = observed ? Audience::subscribers : Audience::all;
    Notice notice{.listeners = listeners, .event = std::move(event), .kind = kind, .audience = audience};
    const auto raised = observed ? std::optional{notice.event.encode(kind)} : std::nullopt;
    const auto posted = recipients(*listeners, kind, audience).empty() ? std::nullopt : borrowed(&notice);
    std::ranges::for_each(posted, [](Notice& queued) static { contain([&queued] { Posted_events::enqueue(std::move(queued)); }); });
    std::ranges::for_each(raised, [&](const rasm_rhino_event& encoded) { Posted_events::synchronous([&] { Posted_events::send(*listeners, encoded, Audience::observers); }); });
}

auto Watcher::ask(rasm_rhino_event_kind kind, std::span<const std::int32_t> layers, const Event& event) const -> std::optional<std::vector<std::int32_t>> {
    const auto held = on_rhino_main_thread() ? receiving(kind) : nullptr;
    const auto unchanged = [](std::int32_t original, std::int32_t offered) static { return offered == original ? original : -1; };
    return borrowed(held.get()).and_then([&](const Listeners& listeners) {
        return Posted_events::synchronous([&] {
            std::vector<std::int32_t> answer{std::from_range, layers};
            std::vector<std::int32_t> staged(layers.size());
            const bool answered = std::ranges::fold_left(recipients(listeners, kind, Audience::all), false, [&](bool prior, const std::shared_ptr<Subscription>& row) {
                const bool accepted = contain(false, [&] {
                    std::ranges::copy(answer, staged.begin());
                    return row->ask(event.encode(kind, staged)).transform([&] { std::ranges::transform(answer, staged, answer.begin(), unchanged); }).has_value();
                });
                return prior || accepted;
            });
            return answered ? std::optional{std::move(answer)} : std::nullopt;
        });
    });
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
    return stage(watch, subscription).and_then([&](std::vector<Attachment> attachments) {
        return require(open_->load(std::memory_order_acquire), Refusal::missing)
            .and_then([&] { return subscriptions_.add([&](rasm_rhino_handle) { return subscription; }); })
            .transform([&](rasm_rhino_handle handle) {
                subscription->adopt();
                sources_.append_range(attachments | std::views::filter(&Attachment::created) | std::views::transform(&Attachment::source));
                std::ranges::for_each(attachments, [](Attachment& target) static { target.source->watcher->publish(std::move(target.listeners)); });
                return handle;
            });
    });
}

State::Source::Source(std::unique_ptr<Watcher> started, std::uint64_t covered) noexcept
    : watcher{std::move(started)}, kinds{covered} {}

State::Source::~Source() {
    contain([this] { watcher->disable(); });
}

auto State::attach(const Watch& watch, Watcher_factory factory, const std::shared_ptr<Subscription>& subscription) -> std::expected<Attachment, Refusal> {
    const auto existing = std::ranges::find_if(sources_, [&](const std::shared_ptr<Source>& source) { return source->kinds == factory.kinds && source->watcher->configuration() == watch; });
    return existing != sources_.end()
               ? std::expected<Attachment, Refusal>{Attachment{.source = *existing, .listeners = (*existing)->watcher->listeners_with(subscription), .created = false}}
               : require(!Watcher::Posted_events::in_host_callback(), Refusal::declined).and_then([&] {
                     const auto source = std::make_shared<Source>(factory.make(watch), factory.kinds);
                     return source->watcher->enable().transform([&] { return Attachment{.source = source, .listeners = source->watcher->listeners_with(subscription), .created = true}; });
                 });
}

auto State::stage(const Watch& watch, const std::shared_ptr<Subscription>& subscription) -> std::expected<std::vector<Attachment>, Refusal> {
    const auto factories = kinds | std::views::transform([selected = subscription->kinds_](rasm_rhino_event_kind kind) -> std::optional<Watcher_factory> {
        const auto bit = bit_for(kind);
        const auto found = (selected & bit) != 0U ? factory_for(kind) : std::nullopt;
        return found && std::countr_zero(found->kinds & selected) == std::countr_zero(bit) ? found : std::nullopt;
    }) | std::views::join | std::ranges::to<std::vector>();
    sources_.reserve(sources_.size() + factories.size());
    return decode_each(factories, [&](Watcher_factory factory) { return attach(watch, factory, subscription); });
}

auto State::retire_idle_windows() noexcept -> void {
    const Protected_region region;
    const auto idle = std::ranges::partition(sources_,
        [this](const std::shared_ptr<Source>& source) { return staging_ || ON_UuidIsNil(source->watcher->configuration().subject) || source->watcher->kinds_.load(std::memory_order_relaxed) != 0U; });
    std::ranges::for_each(idle, [](const std::shared_ptr<Source>& source) static { Protected_region::end(source); });
    sources_.erase(idle.begin(), idle.end());
}

auto State::release(rasm_rhino_handle handle) noexcept -> std::expected<void, Refusal> {
    return all(require(handle.pool == subscriptions_.serial(), Refusal::mismatched), require(on_rhino_main_thread(), Refusal::declined))
        .and_then([&] { return subscriptions_.take(handle); })
        .transform([this](const std::shared_ptr<Subscription>& subscription) noexcept {
            subscription->release();
            std::ranges::for_each(sources_, [](const std::shared_ptr<Source>& source) static { source->watcher->drop_released(); });
            retire_idle_windows();
        });
}

}
