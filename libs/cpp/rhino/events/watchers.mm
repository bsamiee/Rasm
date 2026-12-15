#include "rhino/events/watchers.hpp"

#include <boost/scope/scope_exit.hpp>
#include <dispatch/dispatch.h>

#include <algorithm>
#include <array>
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
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"
#include "rhino/values/registrations.hpp"
#include "rhino/values/retirement.hpp"

namespace rhino::events {

// --- [SERVICES] ------------------------------------------------------------------------

namespace {

constinit std::uint32_t live_loops{0U};

}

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
        wanted_.store(listeners_->kinds, std::memory_order_relaxed);
    });
}

auto Watcher::subscribe(const std::shared_ptr<Subscription>& subscription) -> void { publish(listeners_with(subscription)); }

auto Watcher::drop_released() noexcept -> void {
    const auto current = listeners();
    const auto rows = current ? std::span{current->rows} : std::span<const std::shared_ptr<Subscription>>{};
    wanted_.store(std::ranges::fold_left(rows, std::uint64_t{}, [](std::uint64_t bits, const auto& row) static { return bits | (row->active() ? row->kinds_ : 0U); }), std::memory_order_relaxed);
}

auto Watcher::receiving(rasm_rhino_event_kind kind) const -> std::shared_ptr<const Listeners> {
    auto current = (wanted() & bit_for(kind)) != 0U ? listeners() : nullptr;
    return current && std::ranges::any_of(current->rows, [kind](const auto& row) { return row->receives(kind); }) ? std::move(current) : nullptr;
}

auto Watcher::interested(rasm_rhino_event_kind kind) const -> bool { return receiving(kind) != nullptr; }

auto Watcher::recipients(const Listeners& listeners [[clang::lifetimebound]], rasm_rhino_event_kind kind, rasm_rhino_headless_flags origin, Audience audience) {
    return listeners.rows | std::views::filter([kind, origin, audience](const std::shared_ptr<Subscription>& row) {
        return row->receives(kind, origin) && (audience == Audience::all || row->answers_ == (audience == Audience::answering));
    });
}

struct Watcher::Notice {
    std::shared_ptr<const Listeners> listeners;
    Event event;
    rasm_rhino_event_kind kind;
    rasm_rhino_headless_flags origin;
    Audience audience;
};

class Watcher::Posted_events {
public:
    static auto in_host_callback() noexcept -> bool { return active_callback; }

    template <std::invocable Work>
    static auto synchronous(Work work) {
        const values::Protected_region region;
        const auto restore = boost::scope::make_scope_exit([prior = std::exchange(active_callback, true)] noexcept {
            active_callback = prior;
            queue.gate_.run([] { queue.schedule_when(Phase::blocked); });
        });
        return std::invoke(work);
    }

    static auto send(const Listeners& listeners, const rasm_rhino_event& event, rasm_rhino_headless_flags origin, Audience audience) noexcept -> void {
        std::ranges::for_each(recipients(listeners, event.kind, origin, audience),
            [&event](const std::shared_ptr<Subscription>& row) { values::unpooled_catch([](rasm_rhino_status) static noexcept {}, [&] { row->registration_->notify(event); }); });
    }

    static auto enqueue(std::optional<Notice> posted) noexcept -> void {
        std::ranges::for_each(posted, [](Notice& notice) static {
            values::contain([&notice] {
                queue.gate_.run([&notice] {
                    queue.pending_.push_back(std::move(notice));
                    queue.schedule_when(Phase::idle);
                });
            });
        });
    }

private:
    enum class Phase : std::uint8_t { idle, scheduled, blocked, draining };

    auto schedule_when(Phase previous) noexcept -> void {
        const bool ready = phase_ == previous && !pending_.empty() && (previous != Phase::blocked || !active_callback);
        const auto destination = ready ? std::optional{dispatch_get_main_queue()} : std::nullopt;
        std::ranges::for_each(destination, [this](dispatch_queue_t target) {
            phase_ = Phase::scheduled;
            dispatch_async_f(target, this, [](void* _Nullable context) static noexcept { static_cast<Posted_events*>(context)->drain(); });
        });
    }

    auto drain() noexcept -> void {
        const values::Protected_region region;
        const auto batch = gate_.run([this] {
            phase_ = active_callback ? Phase::blocked : Phase::draining;
            return phase_ == Phase::draining ? std::exchange(pending_, {}) : std::vector<Notice>{};
        });
        std::ranges::for_each(batch, [](const Notice& notice) static {
            @autoreleasepool {
                send(*notice.listeners, notice.event.encode(notice.kind), notice.origin, notice.audience);
            }
        });
        gate_.run([this] {
            phase_ = phase_ == Phase::draining ? Phase::idle : phase_;
            schedule_when(Phase::idle);
        });
    }

    std::vector<Notice> pending_{};
    values::Unfair_lock gate_;
    Phase phase_{Phase::idle};

    [[clang::no_destroy]] static constinit Posted_events queue;
    static inline constinit thread_local bool active_callback{false};
};

constinit Watcher::Posted_events Watcher::Posted_events::queue{};

auto Watcher::deliver_to(const std::shared_ptr<const Listeners>& listeners, rasm_rhino_event_kind kind, Event event) -> void {
    const auto origin = origin_of(event.document);
    const bool inside = (callback_kinds & bit_for(kind)) != 0U && values::on_main_thread();
    const auto audience = inside ? Audience::posted : Audience::all;
    const auto raised = inside ? std::optional{event.encode(kind)} : std::nullopt;
    Posted_events::enqueue(recipients(*listeners, kind, origin, audience).empty()
                               ? std::nullopt
                               : std::optional{Notice{.listeners = listeners, .event = std::move(event), .kind = kind, .origin = origin, .audience = audience}});
    std::ranges::for_each(raised, [&](const rasm_rhino_event& encoded) { Posted_events::synchronous([&] { Posted_events::send(*listeners, encoded, origin, Audience::answering); }); });
}

auto Watcher::ask(rasm_rhino_event_kind kind, std::span<const std::int32_t> layers, const Event& event) const -> std::optional<std::vector<std::int32_t>> {
    const auto held = values::on_main_thread() ? receiving(kind) : nullptr;
    const auto unchanged = [](std::int32_t original, std::int32_t offered) static { return offered == original ? original : -1; };
    return values::borrowed(held.get()).and_then([&](const Listeners& listeners) {
        return Posted_events::synchronous([&] {
            std::vector<std::int32_t> answer{std::from_range, layers};
            std::vector<std::int32_t> staged(layers.size());
            const bool answered = std::ranges::fold_left(recipients(listeners, kind, origin_of(event.document), Audience::all), false, [&](bool prior, const std::shared_ptr<Subscription>& row) {
                const bool accepted = values::contain(false, [&] {
                    std::ranges::copy(answer, staged.begin());
                    return row->ask(event.encode(kind, staged)).transform([&] { std::ranges::transform(answer, staged, answer.begin(), unchanged); }).has_value();
                });
                return prior || accepted;
            });
            return answered ? std::optional{std::move(answer)} : std::nullopt;
        });
    });
}

auto Continuous_loop::begin() -> std::expected<std::unique_ptr<Continuous_loop>, values::Rhino_error> {
    return values::require(values::on_main_thread(), values::Rhino_error::declined)
        .transform([] { return std::unique_ptr<Continuous_loop>{new Continuous_loop}; })
        .and_then([](std::unique_ptr<Continuous_loop> loop) {
            return values::require(live_loops > 1U || ::RhinoEnableContinuousMainLoop(), values::Rhino_error::failed).transform([&loop] { return std::move(loop); });
        });
}

Continuous_loop::Continuous_loop() noexcept { ++live_loops; }

Continuous_loop::~Continuous_loop() {
    std::ranges::for_each(--live_loops == 0U ? std::optional{&::RhinoDisableContinuousMainLoop} : std::nullopt, [](auto disable) static { disable(); });
}

State::State(const ON_UUID& product, std::uint32_t first_pool)
    : open_{std::make_shared<std::atomic<bool>>(true)}, subscriptions_{first_pool}, loops_{first_pool + 1U} {
    const auto attach = [this](std::unique_ptr<Watcher>& watcher) {
        const auto source = std::make_shared<Source>(std::move(watcher), ON_nil_uuid);
        sources_.append_range(source->watcher->attach() ? std::optional{source} : std::nullopt);
    };
    std::ranges::for_each(std::array{application_watcher(), rendering_watcher()}, attach);
    std::ranges::for_each(notification_watchers(product), attach);
}

State::~State() {
    close();
    std::ranges::for_each(subscriptions_.entries(), [](const auto& entry) static {
        const auto subscription = entry.value.get();
        subscription->release();
    });
}

auto State::close() noexcept -> void { open_->store(false, std::memory_order_release); }

State::Source::Source(std::unique_ptr<Watcher> attached, const ON_UUID& watched) noexcept
    : watcher{std::move(attached)}, subject{watched} {}

State::Source::~Source() {
    values::contain([this] {
        watcher->enable(false);
        watcher->detach();
    });
}

auto State::targets(const rasm_rhino_watch& watch) -> std::expected<std::vector<std::shared_ptr<Source>>, values::Rhino_error> {
    const auto subject = std::bit_cast<ON_UUID>(watch.subject);
    auto held = sources_
                | std::views::filter([&](const std::shared_ptr<Source>& source) { return source->subject == subject && (source->watcher->covers() & watch.kinds) != 0U; })
                | std::ranges::to<std::vector>();
    const auto covered = std::ranges::fold_left(held | std::views::transform([](const std::shared_ptr<Source>& source) static { return source->watcher->covers(); }), std::uint64_t{}, std::bit_or{});
    return ON_UuidIsNil(subject) || !held.empty() ? values::require((watch.kinds & ~covered) == 0U, values::Rhino_error::declined).transform([&held] { return std::move(held); })
                                                  : values::require(!Watcher::Posted_events::in_host_callback(), values::Rhino_error::declined).and_then([&subject] {
                                                        const auto source = std::make_shared<Source>(render_window_watcher(subject), subject);
                                                        return source->watcher->attach().transform([&source] { return std::vector{source}; });
                                                    });
}

auto State::watch(const rasm_rhino_watch& watch, rasm_rhino_watch_callbacks callbacks) -> std::expected<rasm_rhino_handle, values::Rhino_error> {
    const bool valid_subject = ON_UuidIsNil(std::bit_cast<ON_UUID>(watch.subject)) ? (watch.kinds & render_window_kinds) == 0U : (watch.kinds & ~render_window_kinds) == 0U;
    const bool valid_answers = watch.answers || (watch.kinds & question_kinds) == 0U;
    return values::all(values::require(watch.kinds != 0U && (watch.kinds & ~all_kinds) == 0U && valid_subject && valid_answers, values::Rhino_error::invalid),
        values::flag_set_of(watch.headless),
        values::require(values::on_main_thread(), values::Rhino_error::declined),
        values::require_callbacks(callbacks),
        values::require(open_->load(std::memory_order_acquire), values::Rhino_error::missing))
        .and_then([&] { return targets(watch); })
        .and_then([&](const std::vector<std::shared_ptr<Source>>& held) {
            const auto subscription = std::make_shared<Subscription>(watch, callbacks, open_);
            const auto published =
                held | std::views::transform([&subscription](const std::shared_ptr<Source>& source) { return source->watcher->listeners_with(subscription); }) | std::ranges::to<std::vector>();
            const auto created = held | std::views::filter([this](const std::shared_ptr<Source>& source) { return !std::ranges::contains(sources_, source); }) | std::ranges::to<std::vector>();
            sources_.reserve(sources_.size() + created.size());
            return subscriptions_.add([&subscription](rasm_rhino_handle) { return subscription; }).transform([&](rasm_rhino_handle handle) {
                subscription->adopt();
                sources_.append_range(created);
                std::ranges::for_each(std::views::zip(held, published), [](const auto& target) static {
                    const auto& [source, listeners] = target;
                    source->watcher->publish(listeners);
                    source->watcher->enable(true);
                });
                return handle;
            });
        });
}

auto State::continue_main_loop() -> std::expected<rasm_rhino_handle, values::Rhino_error> {
    return Continuous_loop::begin().and_then([this](std::unique_ptr<Continuous_loop> loop) { return loops_.add([&loop](rasm_rhino_handle) { return std::move(loop); }); });
}

auto State::retire_idle_windows() noexcept -> void {
    const values::Protected_region region;
    const auto idle = std::ranges::partition(sources_, [](const std::shared_ptr<Source>& source) static { return ON_UuidIsNil(source->subject) || source->watcher->wanted() != 0U; });
    std::ranges::for_each(idle, [](const std::shared_ptr<Source>& source) static { values::Protected_region::end(source); });
    sources_.erase(idle.begin(), idle.end());
}

auto State::release(rasm_rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> {
    const bool looping = handle.pool == loops_.serial();
    return values::all(values::require(looping || handle.pool == subscriptions_.serial(), values::Rhino_error::mismatched), values::require(values::on_main_thread(), values::Rhino_error::declined))
        .and_then([&] {
            return looping ? loops_.remove(handle) : subscriptions_.take(handle).transform([this](const std::shared_ptr<Subscription>& subscription) noexcept {
                subscription->release();
                std::ranges::for_each(sources_, [](const std::shared_ptr<Source>& source) static {
                    source->watcher->drop_released();
                    source->watcher->enable(source->watcher->wanted() != 0U);
                });
                retire_idle_windows();
            });
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto origin_of(std::uint32_t document) -> rasm_rhino_headless_flags {
    const bool headless = values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(document)).transform(&CRhinoDoc::IsHeadless).value_or(false);
    return static_cast<rasm_rhino_headless_flags>(
        (RhinoApp().IsHeadless() ? rasm_rhino_headless_flags_application : rasm_rhino_headless_flags_none) | (headless ? rasm_rhino_headless_flags_documents : rasm_rhino_headless_flags_none));
}

}
