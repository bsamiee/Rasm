#include "watchers.hpp"

#include <dispatch/dispatch.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <stop_token>
#include <utility>
#include <variant>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/traversal.hpp"
#include "events.h"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/callbacks.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/errors.hpp"
#include "rhino/events.h"
#include "rhino/identities.h"
#include "rhino/identities.hpp"
#include "rhino/registrations.hpp"
#include "rhino/text.hpp"
#include "rhino/threads.hpp"

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::Overloaded;

namespace rhino::events {

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr auto immediate_kinds = rhino_event_flags_delete_layer_check
                                 | rhino_event_flags_before_post_read_view_update
                                 | rhino_event_flags_after_post_read_view_update
                                 | rhino_event_flags_document_closing
                                 | kinds_between(rhino_event_flags_display_update_begin, rhino_event_flags_display_update_ended)
                                 | kinds_between(rhino_event_flags_content_blossom_begin, rhino_event_flags_content_blossom_end)
                                 | kinds_between(rhino_event_flags_factory_deleting, rhino_event_flags_factory_deleted);

}

// --- [TYPES] ---------------------------------------------------------------------------

// --- [MAIN_LOOP]

class Continuous_main_loop {
public:
    Continuous_main_loop() { static_cast<void>(::RhinoEnableContinuousMainLoop()); }

    Continuous_main_loop(Continuous_main_loop&&) = delete("every hold shares the one continuous loop of the process");
    auto operator=(Continuous_main_loop&&) -> Continuous_main_loop& = delete("every hold shares the one continuous loop of the process");

    ~Continuous_main_loop() noexcept { values::contain(&::RhinoDisableContinuousMainLoop); }

    static auto shared() -> std::shared_ptr<Continuous_main_loop> {
        [[clang::no_destroy]] static constinit std::weak_ptr<Continuous_main_loop> current{};
        const auto start = [] static {
            auto loop = std::make_shared<Continuous_main_loop>();
            current = loop;
            return loop;
        };
        auto held = current.lock();
        return held ? std::move(held) : start();
    }
};

// --- [SUBSCRIPTIONS]

struct Subscription {
    rhino_watch watch;
    std::weak_ptr<const values::Registration<rhino_watch_callbacks>> registration;

    auto active() const noexcept -> bool {
        const auto held = registration.lock();
        return held && held->active();
    }

    auto kinds() const noexcept -> std::uint64_t { return active() ? watch.kinds : 0U; }

    auto accepts(rhino_event_flags kind, rhino_headless_flags origin, const Event& event) const noexcept -> bool {
        const bool heard = watch.document == CRhinoDoc::NullRuntimeSerialNumber ? (std::to_underlying(origin) & ~std::to_underlying(watch.headless)) == 0U : event.concerns(watch.document);
        return heard && (watch.kinds & kind) != 0U;
    }

    auto immediate(bool main) const noexcept -> bool { return watch.delivery == rhino_event_delivery_any_thread || (main && watch.delivery == rhino_event_delivery_main_thread); }

    auto notify(const rhino_event& event) const noexcept -> void {
        const auto held = registration.lock();
        std::ranges::for_each(borrowed(held.get()), [&event](const auto& callback) { callback.notify(event); });
    }

    auto ask(const rhino_event& event) const noexcept -> bool {
        const auto held = registration.lock();
        return held && held->ask(event);
    }
};

struct Watcher::Listeners {
    std::vector<Subscription> subscriptions;

    auto kinds() const noexcept -> std::uint64_t { return std::ranges::fold_left(subscriptions | std::views::transform(&Subscription::kinds), std::uint64_t{}, std::bit_or{}); }
};

// --- [DELIVERY]

struct Watcher::Notice {
    std::shared_ptr<const Listeners> listeners;
    Event event;
    rhino_event_flags kind;
    bool headless_application;
    bool main;

    auto recipients(this const Notice& self [[clang::lifetimebound]], bool immediate, bool headless_document) {
        const auto origin = values::held_flags(std::array{
            values::Row{.encoded = rhino_headless_flags_application, .decoded = self.headless_application}, values::Row{.encoded = rhino_headless_flags_documents, .decoded = headless_document}
        });
        const bool phase = (immediate_kinds & self.kind) != 0U;
        return self.listeners->subscriptions | std::views::filter([&self, origin, phase, immediate](const Subscription& subscription) {
            return subscription.accepts(self.kind, origin, self.event) && (phase && subscription.immediate(self.main)) == immediate;
        });
    }

    auto send(bool immediate, bool headless_document) const -> void {
        const auto encoded = event.encode(kind);
        std::ranges::for_each(recipients(immediate, headless_document), [&encoded](const Subscription& subscription) { subscription.notify(encoded); });
    }
};

class Watcher::Queue {
public:
    static Queue instance;

    auto enter(bool main) noexcept -> void {
        gate_.run([this, main] noexcept { depth_ += std::size_t{main}; });
    }

    auto leave(bool main) noexcept -> void {
        change([this, main] noexcept { depth_ -= std::size_t{main}; });
    }

    auto post(std::shared_ptr<const Notice> notice) -> void {
        change([this, &notice] { pending_.push_back({.headless = notice->event.document.headless, .notice = std::move(notice)}); });
    }

    auto settle(std::uint32_t document, bool headless) noexcept -> void {
        gate_.run([&] noexcept { std::ranges::for_each(pending_, [&](Pending& entry) noexcept { entry.headless = entry.notice->event.document.serial == document ? headless : entry.headless; }); });
    }

private:
    struct Pending {
        std::optional<bool> headless;
        std::shared_ptr<const Notice> notice;
    };

    auto change(std::invocable auto edit) -> void {
        const bool due = gate_.run([&] {
            std::invoke(edit);
            const bool ready = !scheduled_ && depth_ == 0UZ && !pending_.empty();
            scheduled_ = scheduled_ || ready;
            return ready;
        });
        std::ranges::for_each(borrowed(due ? this : nullptr),
            [](Queue& queue) static noexcept { dispatch_async_f(dispatch_get_main_queue(), &queue, [](void* _Nullable context) static noexcept { static_cast<Queue*>(context)->drain(); }); });
    }

    auto drain() noexcept -> void {
        const values::Protected_region region;
        gate_.run([this] noexcept { sending_.swap(depth_ == 0UZ ? pending_ : sending_); });
        std::ranges::for_each(
            sending_, [](Pending& entry) static noexcept { entry.headless = entry.headless.or_else([&entry] { return Document_origin::from(entry.notice->event.document.serial).headless; }); });
        std::ranges::for_each(sending_, [](const Pending& entry) static noexcept { values::contain([&entry] { entry.notice->send(false, entry.headless.value_or(true)); }); });
        sending_.clear();
        change([this] noexcept { scheduled_ = false; });
    }

    std::size_t depth_{};
    std::vector<Pending> pending_{};
    std::vector<Pending> sending_{};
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
    const auto live = borrowed(object.Document());
    return live ? from(*live) : from(object.DocumentRuntimeSerialNumber());
}

auto Document_origin::from(std::uint32_t serial) -> Document_origin {
    const auto resolve = [serial] { return std::optional{borrowed(CRhinoDoc::FromRuntimeSerialNumber(serial)).transform(&CRhinoDoc::IsHeadless).value_or(true)}; };
    return serial == CRhinoDoc::NullRuntimeSerialNumber ? Document_origin{} : Document_origin{.serial = serial, .headless = values::on_main_thread() ? resolve() : std::nullopt};
}

auto Document_origin::combined_with(Document_origin other) const noexcept -> Document_origin {
    const bool same_document = serial == other.serial;
    const bool known_headless = headless.value_or(false) || other.headless.value_or(false);
    const auto uncertain = same_document ? headless.or_else([&] { return other.headless; }) : std::optional{!headless || !other.headless};
    return {.serial = same_document ? serial : CRhinoDoc::NullRuntimeSerialNumber, .headless = known_headless ? std::optional{true} : uncertain};
}

auto revision_of(const CRhinoObject& object) -> rhino_object_revision { return {.id = values::identity_of(object).id, .serial = object.RuntimeSerialNumber()}; }

auto Event_text::from(const ON_wString& first, const ON_wString& second) -> std::optional<Event_text> {
    values::Text_rows rows;
    auto encoded = rows.try_units(first).and_then([&](std::span<const std::uint16_t> leading) {
        return rows.try_units(second).transform(
            [leading](std::span<const std::uint16_t> trailing) { return Event_text{.units = std::views::concat(leading, trailing) | std::ranges::to<std::vector>(), .split = leading.size()}; });
    });
    return encoded ? std::optional{std::move(*encoded)} : std::nullopt;
}

auto Event::concerns(std::uint32_t serial) const noexcept -> bool {
    const auto* const changed = std::get_if<rhino_document_event>(&data);
    return document.serial == serial || (changed != nullptr && changed->previous == serial);
}

auto Event::encode(rhino_event_flags kind) const -> rhino_event {
    const auto holding = [&](rhino_event_data_kind data_kind, rhino_event_data held) noexcept { return rhino_event{.kind = kind, .document = document.serial, .data_kind = data_kind, .data = held}; };
    return data.visit(Overloaded{
        [&](std::monostate) noexcept { return holding(rhino_event_data_kind_none, {.id = {}}); },
        [&](const rhino_object_event& object) noexcept { return holding(rhino_event_data_kind_object, {.object = object}); },
        [&](const Event_selection& changed) noexcept {
            return holding(rhino_event_data_kind_selection,
                {.selection = {
                     .selected = changed.selected.data(),
                     .deselected = changed.deselected.data(),
                     .selected_count = changed.selected.size(),
                     .deselected_count = changed.deselected.size(),
                     .cleared = changed.cleared,
                     .reserved = 0U
                 }});
        },
        [&](const Event_alias& changed) noexcept {
            auto alias = changed.alias;
            alias.previous_alias = changed.previous.first();
            alias.previous_macro = changed.previous.second();
            return holding(rhino_event_data_kind_alias, {.alias = alias});
        },
        [&](const rhino_document_event& changed) noexcept { return holding(rhino_event_data_kind_document, {.document = changed}); },
        [&](const Event_content& changed) noexcept {
            auto content = changed.content;
            content.before = changed.text.first();
            content.after = changed.text.second();
            return holding(rhino_event_data_kind_content, {.content = content});
        },
        [&](const Event_contents& changed) noexcept {
            return holding(rhino_event_data_kind_contents,
                {.contents = {
                     .editor = changed.editor,
                     .contents = changed.contents.data(),
                     .editable = changed.editable.data(),
                     .excluded_engines = changed.excluded_engines.data(),
                     .content_count = changed.contents.size(),
                     .editable_count = changed.editable.size(),
                     .excluded_engine_count = changed.excluded_engines.size(),
                     .name_loaded = changed.name_loaded,
                     .reserved = {}
                 }});
        },
        [&](const rhino_render_event& render) noexcept { return holding(rhino_event_data_kind_render, {.render = render}); },
        [&](const rhino_toolbar_event& toolbar) noexcept { return holding(rhino_event_data_kind_toolbar, {.toolbar = toolbar}); },
        [&](const rhino_uuid& id) noexcept { return holding(rhino_event_data_kind_id, {.id = id}); }
    });
}

// --- [WATCHER_CALLBACKS]

Watcher::Callback::Callback(const Watcher& owner) noexcept
    : owner_{owner.weak_from_this().lock()}, main_{values::on_main_thread()} {
    Queue::instance.enter(main_);
}

Watcher::Callback::~Callback() noexcept { Queue::instance.leave(main_); }

Watcher::~Watcher() = default;

auto Watcher::ensure_attached() -> std::expected<void, values::Rhino_error> {
    return attached_ ? std::expected<void, values::Rhino_error>{} : attach().transform([this] { attached_ = true; });
}

auto Watcher::closing(const CRhinoDoc& document) -> void { Queue::instance.settle(document.RuntimeSerialNumber(), document.IsHeadless()); }

auto Watcher::Release::operator()(Watcher* _Nullable source) noexcept -> void {
    const auto detach = [source] {
        source->detach();
        values::post([source] { values::Protected_region::end(std::shared_ptr<Watcher>{source}); });
    };
    values::contain([&] { values::on_main_thread() ? detach() : values::post(detach); });
}

auto Watcher::receiving(rhino_event_flags kind) const noexcept -> std::shared_ptr<const Listeners> {
    return interested(kind) ? publication.run([this] noexcept { return listeners_; }) : nullptr;
}

auto Watcher::listeners_with(std::optional<const Subscription&> added) const -> std::shared_ptr<const Listeners> {
    const auto current = publication.run([this] noexcept { return listeners_; });
    auto subscriptions = current ? current->subscriptions | std::views::filter(&Subscription::active) | std::ranges::to<std::vector>() : std::vector<Subscription>{};
    std::ranges::for_each(added, [&subscriptions](const Subscription& subscription) { subscriptions.push_back(subscription); });
    return std::make_shared<const Listeners>(std::move(subscriptions));
}

auto Watcher::publish(std::shared_ptr<const Listeners> listeners) noexcept -> std::uint64_t {
    listeners_.swap(listeners);
    const auto kinds = listeners_->kinds();
    return wanted_.exchange(kinds, std::memory_order_acq_rel) & ~kinds;
}

auto Watcher::drop_retired() noexcept -> void {
    values::contain([this] {
        auto kept = listeners_with(std::nullopt);
        unobserved(publication.run([&] noexcept { return publish(std::move(kept)); }));
    });
}

auto Watcher::deliver_to(std::shared_ptr<const Listeners> listeners, rhino_event_flags kind, Event event) -> void {
    const auto notice = std::make_shared<const Notice>(std::move(listeners), std::move(event), kind, RhinoApp().IsHeadless(), values::on_main_thread());
    const bool deferred = std::ranges::any_of(notice->recipients(false, notice->event.document.headless.value_or(false)), &Subscription::active);
    values::contain([&] { std::ranges::for_each(borrowed(deferred ? &Queue::instance : nullptr), [&notice](Queue& queue) { queue.post(notice); }); });
    notice->send(true, notice->event.document.headless.value_or(true));
}

auto Watcher::vote(const CRhinoDoc& document, std::span<std::int32_t> layers, bool quiet) -> std::optional<int> {
    const Callback callback{*this};
    const auto listeners = callback.owner().transform([](const Watcher& watcher) static { return watcher.receiving(rhino_event_flags_delete_layer_check); }).value_or(nullptr);
    const auto poll = [&](const Listeners&) {
        const Notice notice{
            .listeners = listeners,
            .event = {.document = Document_origin::from(document)},
            .kind = rhino_event_flags_delete_layer_check,
            .headless_application = RhinoApp().IsHeadless(),
            .main = values::on_main_thread()
        };
        std::vector<std::int32_t> answer(layers.size());
        const rhino_event question{
            .kind = notice.kind,
            .document = notice.event.document.serial,
            .data_kind = rhino_event_data_kind_layer_deletion,
            .data = {.layer_deletion = {.layers = answer.data(), .count = answer.size(), .quiet = quiet, .reserved = {}}}
        };
        return std::ranges::fold_left(
            notice.recipients(true, notice.event.document.headless.value_or(true)), std::optional<std::vector<std::int32_t>>{}, [&](auto allowed, const Subscription& subscription) {
                std::ranges::copy(layers, answer.begin());
                const auto narrowed = [&](std::span<const std::int32_t> held) {
                    return std::views::zip_transform([](auto asked, auto answered, auto prior) static { return answered == asked ? prior : -1; }, layers, answer, held)
                           | std::ranges::to<std::vector>();
                };
                return subscription.ask(question) ? std::optional{narrowed(allowed ? std::span<const std::int32_t>{*allowed} : layers)} : std::move(allowed);
            });
    };
    return borrowed(listeners.get()).and_then(poll).transform([layers](const std::vector<std::int32_t>& allowed) {
        enum class Layer_decision : std::uint8_t { none, every, listed };
        const auto count = std::ranges::count_if(allowed, [](std::int32_t layer) static { return layer >= 0; });
        const auto decision = count == 0 ? Layer_decision::none : count == std::ranges::ssize(allowed) ? Layer_decision::every : Layer_decision::listed;
        std::ranges::copy(decision == Layer_decision::listed ? std::span{allowed} : std::span<const std::int32_t>{}, layers.begin());
        return static_cast<int>(decision);
    });
}

// --- [REGISTRATIONS]

Watchers::Watchers(const ON_UUID& product, std::uint32_t first_pool, std::stop_token closing)
    : closing_{std::move(closing)}, product_{product}, subscriptions_{first_pool}, loops_{first_pool + 1U} {}

auto Watchers::watch(const rhino_watch& watch, rhino_watch_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error> {
    const auto subject = std::bit_cast<ON_UUID>(watch.subject);
    const auto raised = ON_UuidIsNil(subject) ? std::ranges::fold_left(watch_sources() | std::views::transform(&Watch_source::kinds), std::uint64_t{}, std::bit_or{}) : render_window_kinds;
    const bool answerable = watch.delivery != rhino_event_delivery_posted || (watch.kinds & rhino_event_flags_delete_layer_check) == 0U;
    return values::all(values::require(watch.kinds != 0U && (watch.kinds & ~raised) == 0U && answerable, values::Rhino_error::invalid),
        values::enumerator_of(watch.delivery),
        values::flag_set_of(watch.headless),
        values::require_main_thread(),
        values::require_callbacks(callbacks))
        .and_then([&] {
            const std::shared_ptr<values::Registration<rhino_watch_callbacks>> registration{
                new values::Registration<rhino_watch_callbacks>{callbacks, closing_}, values::Release_on_main_thread<values::Registration<rhino_watch_callbacks>>{}
            };
            Watch_registration watcher{registration};
            return attach(watcher, watch, subject).and_then([&] {
                const Subscription subscription{.watch = watch, .registration = registration};
                auto snapshots = watcher.sources | std::views::transform([&](const auto& source) { return std::pair{source, source->listeners_with(subscription)}; }) | std::ranges::to<std::vector>();
                return subscriptions_.emplace(std::move(watcher)).transform([&](rhino_handle handle) noexcept {
                    Watcher::publication.run([&] noexcept {
                        registration->adopt();
                        std::ranges::for_each(snapshots, [](auto& snapshot) static noexcept { static_cast<void>(snapshot.first->publish(std::move(snapshot.second))); });
                    });
                    return handle;
                });
            });
        });
}

auto Watchers::attach(Watch_registration& registration, const rhino_watch& watch, const ON_UUID& subject) -> std::expected<void, values::Rhino_error> {
    const auto attach_source = [&](std::shared_ptr<Watcher> source) { return registration.sources.emplace_back(std::move(source))->ensure_attached(); };
    const auto sources = watch_sources();
    const bool global = ON_UuidIsNil(subject);
    registration.sources.reserve(global ? sources.size() : 1UZ);
    return global ? each(sources | std::views::filter([&watch](const Watch_source& source) { return (source.kinds & watch.kinds) != 0U; }),
                        [&](const Watch_source& source) { return attach_source(source.start(product_)); })
                  : render_window_watcher(subject).transform([&](std::shared_ptr<Watcher> source) { registration.sources.push_back(std::move(source)); });
}

Watchers::Watch_registration::Watch_registration(std::shared_ptr<values::Registration<rhino_watch_callbacks>> callbacks) noexcept
    : registration{std::move(callbacks)} {}

Watchers::Watch_registration::~Watch_registration() noexcept {
    const values::Protected_region region;
    std::ranges::for_each(borrowed(registration.get()), &values::Registration<rhino_watch_callbacks>::retire);
    std::ranges::for_each(sources, [](auto& source) static noexcept {
        source->drop_retired();
        values::Protected_region::end(std::move(source));
    });
}

auto Watchers::continue_main_loop() -> std::expected<rhino_handle, values::Rhino_error> {
    return values::require_main_thread().and_then([this] { return loops_.emplace(Continuous_main_loop::shared()); });
}

auto Watchers::release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> {
    const bool looping = handle.pool == loops_.serial();
    return values::all(values::require(looping || handle.pool == subscriptions_.serial(), values::Rhino_error::mismatched), values::require_main_thread()).and_then([&] {
        return looping ? loops_.remove(handle) : subscriptions_.remove(handle);
    });
}

}
