#include "rhino/events/watchers.hpp"

#include <boost/scope/scope_exit.hpp>
#include <dispatch/dispatch.h>

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <list>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/values/enumerations.hpp"
#include "rhino/values/registrations.hpp"

namespace rhino::events {

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr auto phase_kinds = bit_for(rhino_event_kind_before_post_read_view_update)
                             | bit_for(rhino_event_kind_after_post_read_view_update)
                             | bit_for(rhino_event_kind_document_closing)
                             | bits_between(rhino_event_kind_display_update_begin, rhino_event_kind_display_update_ended)
                             | bits_between(rhino_event_kind_content_blossom_begin, rhino_event_kind_content_blossom_end)
                             | bits_between(rhino_event_kind_factory_deleting, rhino_event_kind_factory_deleted);

constexpr auto ballot_kind = rhino_event_kind_delete_layer_check;

}

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

constexpr auto origin_of(bool headless_application, bool headless_document) noexcept -> rhino_headless_flags {
    return static_cast<rhino_headless_flags>(
        (headless_application ? rhino_headless_flags_application : rhino_headless_flags_none) | (headless_document ? rhino_headless_flags_documents : rhino_headless_flags_none));
}

}

class Continuous_loop {
public:
    static auto acquire() -> std::expected<std::shared_ptr<Continuous_loop>, values::Rhino_error> {
        const auto start = [] static {
            return values::require(::RhinoEnableContinuousMainLoop(), values::Rhino_error::failed).transform([] static {
                std::shared_ptr<Continuous_loop> loop{&lease, [](const Continuous_loop*) static noexcept { values::contain(&::RhinoDisableContinuousMainLoop); }};
                current = loop;
                return loop;
            });
        };
        auto held = current.lock();
        return held ? std::expected<std::shared_ptr<Continuous_loop>, values::Rhino_error>{std::move(held)} : start();
    }

private:
    static Continuous_loop lease;
    [[clang::no_destroy]] static inline constinit std::weak_ptr<Continuous_loop> current{};
};

constinit Continuous_loop Continuous_loop::lease{};

class Subscription {
public:
    Subscription(const rhino_watch& watch, std::optional<std::uint32_t> document, std::shared_ptr<const std::atomic<bool>> open) noexcept
        : open_{std::move(open)}, kinds_{watch.kinds}, document_{document}, headless_{watch.headless}, delivery_{watch.delivery}, answers_{watch.answers} {}

    auto adopt(std::shared_ptr<values::Registration<rhino_watch_callbacks>> registration) noexcept -> void {
        registration->adopt();
        gate_.run([&] noexcept { registration_ = std::move(registration); });
    }

    auto withdraw() noexcept {
        return gate_.run([this] noexcept { return std::move(registration_); });
    }

    auto kinds() const noexcept -> std::uint64_t { return active() ? kinds_ : 0U; }

    auto accepts(rhino_event_kind kind, rhino_headless_flags origin, const Event& event) const noexcept -> bool {
        return (kinds_ & bit_for(kind)) != 0U && (std::to_underlying(origin) & ~std::to_underlying(headless_)) == 0U
               && (!document_ || event.document.serial == *document_ || event.reported_document == document_);
    }

    auto inline_observation(bool phase, bool main) const noexcept -> bool {
        return phase && (delivery_ == rhino_watch_delivery_sdk_phase || (delivery_ == rhino_watch_delivery_default && main && answers_));
    }

    auto answers(bool main) const noexcept -> bool { return answers_ && (main || delivery_ != rhino_watch_delivery_default); }

    auto active() const noexcept -> bool {
        return open_->load(std::memory_order_acquire) && gate_.run([this] noexcept { return static_cast<bool>(registration_); });
    }

    auto notify(const rhino_event& event) const noexcept -> void {
        const auto held = pin();
        std::ranges::for_each(values::borrowed(held.get()), [&event](const auto& registration) { registration.notify(event); });
    }

    auto answer(const rhino_event& ballot) const noexcept -> bool {
        const auto held = pin();
        return held && held->ask(ballot) && active();
    }

private:
    auto pin() const noexcept -> std::shared_ptr<const values::Registration<rhino_watch_callbacks>> {
        return gate_.run([this] noexcept { return open_->load(std::memory_order_acquire) ? registration_ : nullptr; });
    }

    std::shared_ptr<const std::atomic<bool>> open_;
    std::shared_ptr<values::Registration<rhino_watch_callbacks>> registration_{};
    std::uint64_t kinds_;
    std::optional<std::uint32_t> document_;
    rhino_headless_flags headless_;
    values::Unfair_lock gate_{};
    rhino_watch_delivery delivery_;
    bool answers_;
};

struct Watcher::Listeners {
    std::vector<std::shared_ptr<Subscription>> rows;

    auto kinds() const noexcept -> std::uint64_t { return std::ranges::fold_left(rows | std::views::transform(&Subscription::kinds), std::uint64_t{}, std::bit_or{}); }
};

struct Watcher::Notice {
    std::shared_ptr<const Listeners> listeners;
    Event event;
    rhino_event_kind kind;
    bool headless_application;
    bool main;

    auto recipients(this const Notice& self [[clang::lifetimebound]], bool inline_observation, bool headless_document) {
        const auto origin = origin_of(self.headless_application, headless_document);
        const bool phase = (phase_kinds & bit_for(self.kind)) != 0U;
        return self.listeners->rows | std::views::filter([&self, origin, phase, inline_observation](const auto& row) {
            return row->accepts(self.kind, origin, self.event) && row->inline_observation(phase, self.main) == inline_observation;
        });
    }

    auto send(bool inline_observation) const -> void {
        const auto& document = event.document;
        const bool headless = document.headless.or_else([&] { return Document_origin::from(document.serial).headless; }).value_or(true);
        const auto wire = event.encode(kind);
        std::ranges::for_each(recipients(inline_observation, headless), [&wire](const auto& row) { row->notify(wire); });
    }
};

class Watcher::Queue {
public:
    static Queue instance;

    auto inside() const noexcept -> bool {
        return gate_.run([this] noexcept { return depth_ != 0UZ; });
    }

    auto enter() noexcept -> void {
        gate_.run([this] noexcept { ++depth_; });
    }

    auto leave() noexcept -> void {
        const auto claimed = gate_.run([this] noexcept {
            --depth_;
            return schedule();
        });
        std::ranges::for_each(claimed, &Drain::dispatch);
    }

    auto post(Notice&& notice) -> const Notice& {
        const auto stored = gate_.run([&] { return std::cref(pending_.emplace_back(std::move(notice))); });
        return stored.get();
    }

private:
    struct Drain {
        std::reference_wrapper<Queue> queue;

        auto dispatch() const noexcept -> void {
            dispatch_async_f(dispatch_get_main_queue(), &queue.get(), [](void* _Nullable context) static noexcept { static_cast<Queue*>(context)->drain(); });
        }
    };

    auto schedule() noexcept -> std::optional<Drain> {
        const bool due = !scheduled_ && depth_ == 0UZ && !pending_.empty();
        scheduled_ = scheduled_ || due;
        return due ? std::optional{Drain{.queue = *this}} : std::nullopt;
    }

    auto drain() noexcept -> void {
        const values::Protected_region region;
        const auto batch = gate_.run([this] noexcept { return depth_ == 0UZ ? std::exchange(pending_, {}) : std::list<Notice>{}; });
        std::ranges::for_each(batch, [](const Notice& notice) static noexcept { values::contain([&notice] { notice.send(false); }); });
        const auto claimed = gate_.run([this] noexcept {
            scheduled_ = false;
            return schedule();
        });
        std::ranges::for_each(claimed, &Drain::dispatch);
    }

    std::size_t depth_{};
    std::list<Notice> pending_{};
    values::Unfair_lock gate_{};
    bool scheduled_{};
};

[[clang::no_destroy]] constinit Watcher::Queue Watcher::Queue::instance{};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EVENTS]

auto Document_origin::from(const CRhinoDoc& document) -> Document_origin { return {.serial = document.RuntimeSerialNumber(), .headless = document.IsHeadless()}; }

auto Document_origin::from(std::optional<const CRhinoDoc&> document) -> Document_origin {
    return document.transform([](const CRhinoDoc& live) static { return from(live); }).value_or(Document_origin{});
}

auto Document_origin::from(const CRhinoObject& object) -> Document_origin {
    const auto live = values::borrowed(object.Document());
    return live ? from(*live) : from(object.DocumentRuntimeSerialNumber());
}

auto Document_origin::from(std::uint32_t serial) -> Document_origin {
    const auto resolve = [serial] { return std::optional{values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(serial)).transform(&CRhinoDoc::IsHeadless).value_or(true)}; };
    return serial == CRhinoDoc::NullRuntimeSerialNumber ? Document_origin{} : Document_origin{.serial = serial, .headless = values::on_main_thread() ? resolve() : std::nullopt};
}

auto Document_origin::combined_with(Document_origin other) const noexcept -> Document_origin {
    const bool same_document = serial == other.serial;
    const bool known_headless = headless.value_or(false) || other.headless.value_or(false);
    const auto uncertain = same_document ? headless.or_else([&] { return other.headless; }) : std::optional{!headless || !other.headless};
    return {.serial = same_document ? serial : CRhinoDoc::NullRuntimeSerialNumber, .headless = known_headless ? std::optional{true} : uncertain};
}

auto Event_text::from(const ON_wString& first, const ON_wString& second) -> std::optional<Event_text> {
    values::Text_rows rows;
    auto encoded = rows.try_units(first).and_then([&](std::span<const std::uint16_t> leading) {
        return rows.try_units(second).transform(
            [leading](std::span<const std::uint16_t> trailing) { return Event_text{.units = std::views::concat(leading, trailing) | std::ranges::to<std::vector>(), .split = leading.size()}; });
    });
    return encoded ? std::optional{std::move(*encoded)} : std::nullopt;
}

auto Event::encode(rhino_event_kind kind) const -> rhino_event {
    const auto build = [&](std::span<const rhino_uuid> ids, std::span<const std::uint32_t> serials, std::span<const std::uint16_t> units, std::size_t split) noexcept {
        return rhino_event{
            .ids = ids.data(),
            .numbers = serials.data(),
            .layers = nullptr,
            .id_count = ids.size(),
            .number_count = serials.size(),
            .layer_count = 0UZ,
            .split = split,
            .text = {.units = units.data(), .count = units.size()},
            .id = id,
            .kind = kind,
            .document = reported_document.value_or(document.serial),
            .serial = serial,
            .value = value,
            .previous = previous,
            .index = index,
            .flag = flag,
            .reserved = {}
        };
    };
    return rows.visit(values::Overloaded{
        [&build](const Event_objects& objects) noexcept { return build(objects.ids, objects.serials, {}, objects.split); },
        [&build](const Event_text& text) noexcept { return build({}, {}, text.units, text.split); }
    });
}

// --- [WATCHES]

Watcher::Callback::Callback(const Watcher& owner) noexcept
    : owner_{owner.weak_from_this().lock()} {
    Queue::instance.enter();
}

Watcher::Callback::~Callback() noexcept { Queue::instance.leave(); }

Watcher::~Watcher() = default;

auto Watcher::ensure_attached() -> std::expected<void, values::Rhino_error> {
    const auto open = [this] {
        attachment_ = Attachment::attaching;
        auto retry = boost::scope::make_scope_exit([this] noexcept { attachment_ = Attachment::detached; });
        return attach().transform([&] {
            attachment_ = Attachment::attached;
            retry.set_active(false);
        });
    };
    return attachment_ == Attachment::detached && !Queue::instance.inside() ? open() : values::require(attached(), values::Rhino_error::declined);
}

auto Watcher::receiving(rhino_event_kind kind) const noexcept -> std::shared_ptr<const Listeners> {
    return interested(kind) ? publication.run([this] noexcept { return listeners_; }) : nullptr;
}

auto Watcher::including(const std::shared_ptr<Subscription>& subscription) const -> std::shared_ptr<const Listeners> {
    const auto current = publication.run([this] noexcept { return listeners_; });
    auto rows = current ? current->rows | std::views::filter(&Subscription::active) | std::ranges::to<std::vector>() : std::vector<std::shared_ptr<Subscription>>{};
    rows.emplace_back(subscription);
    return std::make_shared<const Listeners>(std::move(rows));
}

auto Watcher::publish(std::shared_ptr<const Listeners> listeners) noexcept -> void {
    listeners_.swap(listeners);
    wanted_.store(listeners_->kinds(), std::memory_order_release);
}

auto Watcher::discard_inactive() noexcept -> void {
    const auto [stopped, _] = publication.run([this] noexcept {
        const auto kinds = listeners_ ? listeners_->kinds() : 0U;
        const auto lost = wanted_.exchange(kinds, std::memory_order_acq_rel) & ~kinds;
        return std::pair{lost, kinds == 0U ? std::exchange(listeners_, nullptr) : nullptr};
    });
    unobserved(stopped);
}

auto Watcher::deliver_to(const std::shared_ptr<const Listeners>& listeners, rhino_event_kind kind, Event event) -> void {
    Notice notice{.listeners = listeners, .event = std::move(event), .kind = kind, .headless_application = RhinoApp().IsHeadless(), .main = values::on_main_thread()};
    const auto post = [&] -> const Notice& { return Queue::instance.post(std::move(notice)); };
    const auto& held = std::ranges::any_of(notice.recipients(false, notice.event.document.headless.value_or(false)), &Subscription::active) ? values::contain(std::cref(notice), post) : notice;
    held.send(true);
}

auto Watcher::vote(const CRhinoDoc& document, std::span<std::int32_t> layers, bool quiet) -> std::optional<int> {
    const Callback callback{*this};
    const auto listeners = callback.owner().transform([](const Watcher& held) static { return held.receiving(ballot_kind); }).value_or(nullptr);
    return values::borrowed(listeners.get()).and_then([&](const Listeners& held) -> std::optional<int> {
        const Event event{.document = Document_origin::from(document), .flag = quiet};
        const auto origin = origin_of(RhinoApp().IsHeadless(), event.document.headless.value_or(true));
        const bool main = values::on_main_thread();
        auto voters = held.rows | std::views::filter([&](const auto& row) { return row->answers(main) && row->accepts(ballot_kind, origin, event) && row->active(); });
        const auto tally = [&] -> std::optional<int> {
            std::vector<std::int32_t> ballot(layers.size());
            auto wire = event.encode(ballot_kind);
            wire.layers = ballot.data();
            wire.layer_count = ballot.size();

            const auto retained = std::ranges::fold_left(voters, std::optional<std::vector<std::int32_t>>{}, [&](auto result, const auto& row) {
                std::ranges::copy(layers, ballot.begin());
                const auto allowed = [&](std::span<const std::int32_t> kept) {
                    return std::views::zip_transform([](auto original, auto choice, auto prior) static { return choice == original ? prior : -1; }, layers, ballot, kept)
                           | std::ranges::to<std::vector>();
                };
                return row->answer(wire) ? std::optional{allowed(result ? std::span<const std::int32_t>{*result} : layers)} : std::move(result);
            });
            return retained.transform([&](const auto& kept) {
                enum class Layer_decision : std::uint8_t { deny, allow, partial };
                const auto count = std::ranges::count_if(kept, [](std::int32_t layer) static { return layer >= 0; });
                const auto decision = count == 0 ? Layer_decision::deny : count == std::ranges::ssize(kept) ? Layer_decision::allow : Layer_decision::partial;
                switch (decision) {
                case Layer_decision::deny:
                case Layer_decision::allow:
                    return static_cast<int>(decision);
                case Layer_decision::partial:
                    std::ranges::copy(kept, layers.begin());
                    return static_cast<int>(decision);
                }
                __builtin_verbose_trap("events", "layer decision outside Layer_decision");
            });
        };
        return voters.empty() ? std::nullopt : tally();
    });
}

Watchers::Watchers(const ON_UUID& product, std::uint32_t first_pool)
    : open_{std::make_shared<std::atomic<bool>>(true)}, product_{product}, subscriptions_{first_pool}, loops_{first_pool + 1U} {}

Watchers::~Watchers() { close(); }

auto Watchers::watch(const rhino_watch& watch, rhino_watch_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error> { return register_watch(watch, callbacks, std::nullopt); }

auto Watchers::watch_document(const rhino_watch& watch, std::uint32_t document, rhino_watch_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error> {
    return values::require(document != CRhinoDoc::NullRuntimeSerialNumber, values::Rhino_error::invalid).and_then([&] { return register_watch(watch, callbacks, document); });
}

auto Watchers::register_watch(const rhino_watch& watch, rhino_watch_callbacks callbacks, std::optional<std::uint32_t> document) -> std::expected<rhino_handle, values::Rhino_error> {
    const auto subject = std::bit_cast<ON_UUID>(watch.subject);
    const auto global = std::ranges::fold_left(watch_sources() | std::views::transform(&Watch_source::kinds), std::uint64_t{}, std::bit_or{});
    const auto allowed = ON_UuidIsNil(subject) ? global : render_window_kinds;
    return values::all(values::require(watch.kinds != 0U && (watch.kinds & ~allowed) == 0U && (watch.answers || (watch.kinds & bit_for(ballot_kind)) == 0U), values::Rhino_error::invalid),
        values::enumerator_of(watch.delivery),
        values::flag_set_of(watch.headless),
        values::require_main_thread(),
        values::require_callbacks(callbacks),
        values::require(open_->load(std::memory_order_acquire), values::Rhino_error::missing))
        .and_then([&] {
            const auto subscription = std::make_shared<Subscription>(watch, document, open_);
            Binding binding{subscription};
            return attach(binding, watch, subject).and_then([&] {
                auto snapshots = binding.sources | std::views::transform([&](const auto& source) { return std::pair{source, source->including(subscription)}; }) | std::ranges::to<std::vector>();
                std::shared_ptr<values::Registration<rhino_watch_callbacks>> registration{
                    new values::Registration<rhino_watch_callbacks>{callbacks}, values::Release_on_main_thread<values::Registration<rhino_watch_callbacks>>{}
                };
                return commit_.run([&] {
                    return values::require(open_->load(std::memory_order_relaxed), values::Rhino_error::missing)
                        .and_then([&] { return subscriptions_.emplace(std::move(binding)); })
                        .transform([&](rhino_handle handle) noexcept {
                            Watcher::publication.run([&] noexcept {
                                subscription->adopt(std::move(registration));
                                std::ranges::for_each(snapshots, [](auto& snapshot) static noexcept { snapshot.first->publish(std::move(snapshot.second)); });
                            });
                            return handle;
                        });
                });
            });
        });
}

auto Watchers::attach(Binding& binding, const rhino_watch& watch, const ON_UUID& subject) -> std::expected<void, values::Rhino_error> {
    const auto attach_source = [&](std::shared_ptr<Watcher> source) { return binding.sources.emplace_back(std::move(source))->ensure_attached(); };
    const auto sources = watch_sources();
    const bool global = ON_UuidIsNil(subject);
    binding.sources.reserve(global ? sources.size() : 1UZ);
    return global ? values::each(sources | std::views::filter([&watch](const Watch_source& source) { return (source.kinds & watch.kinds) != 0U; }),
                        [&](const Watch_source& source) { return attach_source(source.start(product_)); })
                  : render_window_watcher(subject).transform([&](std::shared_ptr<Watcher> source) { binding.sources.push_back(std::move(source)); });
}

Watchers::Binding::Binding(std::shared_ptr<Subscription> held) noexcept
    : subscription{std::move(held)} {}

Watchers::Binding::~Binding() noexcept {
    const values::Protected_region region;
    const auto retired = subscription ? subscription->withdraw() : nullptr;
    std::ranges::for_each(sources, [](auto& source) static noexcept {
        source->discard_inactive();
        values::Protected_region::end(std::move(source));
    });
}

auto Watchers::continue_main_loop() -> std::expected<rhino_handle, values::Rhino_error> {
    return values::all(values::require_main_thread(), values::require(open_->load(std::memory_order_acquire), values::Rhino_error::missing))
        .and_then(Continuous_loop::acquire)
        .and_then([this](std::shared_ptr<Continuous_loop> loop) {
            return commit_.run([&] { return values::require(open_->load(std::memory_order_relaxed), values::Rhino_error::missing).and_then([&] { return loops_.emplace(std::move(loop)); }); });
        });
}

auto Watchers::release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> {
    const bool looping = handle.pool == loops_.serial();
    return values::all(values::require(looping || handle.pool == subscriptions_.serial(), values::Rhino_error::mismatched), values::require_main_thread()).and_then([&] {
        return looping ? loops_.remove(handle) : subscriptions_.remove(handle);
    });
}

auto Watchers::close() noexcept -> void {
    commit_.run([this] noexcept { open_->store(false, std::memory_order_release); });
}

}
