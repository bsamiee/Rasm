#include "watchers.h"

#include <boost/scope/scope_exit.hpp>
#include <dispatch/dispatch.h>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <compare>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <map>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <stop_token>
#include <thread>
#include <type_traits>
#include <utility>
#include <vector>

#include "changes.hxx"
#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "rhino/arguments.hxx"
#include "rhino/boundary.hxx"
#include "rhino/buffers.h"
#include "rhino/enumerations.hxx"
#include "rhino/errors.hxx"
#include "rhino/identities.h"
#include "rhino/identities.hxx"
#include "rhino/registrations.hxx"
#include "rhino/render/sessions.hxx"
#include "rhino/text.hxx"
#include "rhino/threads.hxx"
#include "watchers.hxx"

using data::outcomes::all;
using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::each;
using data::outcomes::Overloaded;
using data::outcomes::require;

namespace rhino::events {

// --- [VALUES] --------------------------------------------------------------------------

extern "C" {
extern const ON_UUID RHINO_UI_FILE_OPEN_EVENT;
extern const ON_UUID RHINO_UI_FILE_CLOSED_EVENT;
extern const ON_UUID RHINO_UI_FILE_MACRO_NEW_EVENT;
extern const ON_UUID RHINO_UI_FILE_MACRO_DELETE_EVENT;
extern const ON_UUID RHINO_UI_FILE_MACRO_MODIFIED_EVENT;
}

namespace {

constexpr auto kinds_between(rhino_event_flags first, rhino_event_flags last) noexcept -> std::uint64_t { return last | (last - first); }

constexpr auto rendering_kinds = kinds_between(rhino_event_flags_lazy_timer, rhino_event_flags_texture_mapping_table_changed);

constexpr auto immediate_kinds = rhino_event_flags_delete_layer_check
                                 | rhino_event_flags_before_post_read_view_update
                                 | kinds_between(rhino_event_flags_display_update_begin, rhino_event_flags_display_update_ended)
                                 | kinds_between(rhino_event_flags_content_blossom_begin, rhino_event_flags_content_blossom_end)
                                 | kinds_between(rhino_event_flags_factory_deleting, rhino_event_flags_factory_deleted);

constexpr auto content_texts = values::Correspondence{
    values::Row{.encoded = rhino_content_text_name, .decoded = &CRhRdkContent::InstanceName},
    values::Row{.encoded = rhino_content_text_notes, .decoded = &CRhRdkContent::Notes},
    values::Row{.encoded = rhino_content_text_tags, .decoded = &CRhRdkContent::Tags}
};

constexpr auto render_window_events = values::Correspondence{
    values::Row{.encoded = rhino_event_flags_render_window_channel, .decoded = IRhRdkRenderWindow::IEventWatcher::Hints::Channel},
    values::Row{.encoded = rhino_event_flags_render_window_session_state, .decoded = IRhRdkRenderWindow::IEventWatcher::Hints::SessionState},
    values::Row{.encoded = rhino_event_flags_render_window_post_effect_progress, .decoded = IRhRdkRenderWindow::IEventWatcher::Hints::PostEffectProgress},
    values::Row{.encoded = rhino_event_flags_render_window_histogram, .decoded = IRhRdkRenderWindow::IEventWatcher::Hints::Histogram},
    values::Row{.encoded = rhino_event_flags_render_window_post_effect_on_off, .decoded = IRhRdkRenderWindow::IEventWatcher::Hints::PostEffectOnOff}
};

constexpr auto render_window_kinds = std::ranges::fold_left(render_window_events.rows, std::uint64_t{}, [](auto mask, const auto& event) static { return mask | event.encoded; });

// --- [TYPES] ---------------------------------------------------------------------------

// --- [EVENTS]

struct Document_origin {
    std::uint32_t serial{};
    std::optional<bool> headless{false};
};

struct Event {
    rhino_event_data_kind kind{rhino_event_data_kind_none};
    rhino_event_data data{.id = {}};
    Document_origin document{};
    std::shared_ptr<const void> held{};

    auto concerns(std::uint32_t serial) const noexcept -> bool { return document.serial == serial || (kind == rhino_event_data_kind_document && data.document.previous == serial); }

    auto raised_as(rhino_event_flags flag) const noexcept -> rhino_event { return {.kind = flag, .document = document.serial, .data_kind = kind, .data = data}; }
};

// --- [ORIGINS]

auto origin_of(const CRhinoDoc& document) -> Document_origin { return {.serial = document.RuntimeSerialNumber(), .headless = document.IsHeadless()}; }

auto origin_of(std::uint32_t serial) -> Document_origin {
    const auto resolve = [serial] { return std::optional{borrowed(CRhinoDoc::FromRuntimeSerialNumber(serial)).transform(&CRhinoDoc::IsHeadless).value_or(true)}; };
    return serial == CRhinoDoc::NullRuntimeSerialNumber ? Document_origin{} : Document_origin{.serial = serial, .headless = values::on_main_thread() ? resolve() : std::nullopt};
}

auto origin_of(std::optional<const CRhinoDoc&> live, std::uint32_t serial) -> Document_origin { return live ? origin_of(*live) : origin_of(serial); }

auto serial_of(const CRhinoObject& object) -> std::uint32_t { return object.DocumentRuntimeSerialNumber(); }

auto serial_of(const CRhRdkContent& content) -> std::uint32_t { return CRhinoDoc::RuntimeSerialNumber(content.DocumentAssoc()); }

auto origin_of(const CRhinoObject& object) -> Document_origin { return origin_of(borrowed<const CRhinoDoc>(object.Document()), serial_of(object)); }

auto origin_of(const CRhRdkContent& content) -> Document_origin { return origin_of(borrowed<const CRhinoDoc>(content.DocumentAssoc()), CRhinoDoc::NullRuntimeSerialNumber); }

auto origin_of(const CRhRdkDocument& document) -> Document_origin { return origin_of(borrowed<const CRhinoDoc>(document.RhinoDoc()), document.RhinoDocSerial()); }

auto origin_among(std::ranges::input_range auto&& subjects) -> Document_origin {
    const auto joined = [](Document_origin held, Document_origin next) static {
        const bool same_document = held.serial == next.serial;
        const bool known_headless = held.headless.value_or(false) || next.headless.value_or(false);
        const auto uncertain = same_document ? held.headless.or_else([&] { return next.headless; }) : std::optional{!held.headless || !next.headless};
        return Document_origin{.serial = same_document ? held.serial : CRhinoDoc::NullRuntimeSerialNumber, .headless = known_headless ? std::optional{true} : uncertain};
    };
    const auto add = [&joined](std::optional<Document_origin> held, const auto& subject) {
        const bool known = held && held->serial == serial_of(subject);
        return known ? held : std::optional{held ? joined(*held, origin_of(subject)) : origin_of(subject)};
    };
    return std::ranges::fold_left(std::forward<decltype(subjects)>(subjects), std::optional<Document_origin>{}, add).value_or(Document_origin{});
}

// --- [PAYLOADS]

auto revision_of(const CRhinoObject& object) -> rhino_object_revision { return {.id = values::identity_of(object).id, .serial = object.RuntimeSerialNumber()}; }

auto id_of(const CRhRdkContent& content) -> rhino_uuid { return std::bit_cast<rhino_uuid>(content.InstanceId()); }

auto contents_of(const CRhRdkContentArray& contents [[clang::lifetimebound]]) {
    return std::span{contents} | std::views::transform([](const CRhRdkContent* content) static { return borrowed(content); }) | std::views::join;
}

auto ids_of(const CRhRdkContentArray& contents) -> std::vector<rhino_uuid> { return contents_of(contents) | std::views::transform(id_of) | std::ranges::to<std::vector>(); }

auto ids_of(CRhRdkUuidCollection walked) -> std::vector<rhino_uuid> {
    std::vector<rhino_uuid> ids(values::bounded_count<std::size_t>(walked.Count()).value_or(0UZ));
    walked.ResetIterator();
    std::ranges::generate(ids, [&walked] {
        UUID id{};
        static_cast<void>(walked.Next(id));
        return std::bit_cast<rhino_uuid>(id);
    });
    return ids;
}

auto event_of(const rhino_object_event& object, Document_origin document) -> Event { return {.kind = rhino_event_data_kind_object, .data = {.object = object}, .document = document}; }

auto event_of(const rhino_document_event& changed, Document_origin document) -> Event { return {.kind = rhino_event_data_kind_document, .data = {.document = changed}, .document = document}; }

auto event_of(const rhino_content_event& content, Document_origin document = {}) -> Event { return {.kind = rhino_event_data_kind_content, .data = {.content = content}, .document = document}; }

auto event_of(const rhino_render_event& render, Document_origin document = {}) -> Event { return {.kind = rhino_event_data_kind_render, .data = {.render = render}, .document = document}; }

auto event_of(const rhino_toolbar_event& toolbar) -> Event { return {.kind = rhino_event_data_kind_toolbar, .data = {.toolbar = toolbar}}; }

auto event_of(const rhino_uuid& id, Document_origin document = {}) -> Event { return {.kind = rhino_event_data_kind_id, .data = {.id = id}, .document = document}; }

auto selection_event(std::vector<rhino_object_revision> selected, std::vector<rhino_object_revision> deselected, Document_origin document, std::int32_t cleared = 0) -> Event {
    const auto held = std::make_shared<const std::array<std::vector<rhino_object_revision>, 2>>(std::array{std::move(selected), std::move(deselected)});
    const auto& [on, off] = *held;
    return {
        .kind = rhino_event_data_kind_selection,
        .data = {.selection = {.selected = on.data(), .deselected = off.data(), .selected_count = on.size(), .deselected_count = off.size(), .cleared = cleared, .reserved = 0U}},
        .document = document,
        .held = held
    };
}

auto contents_event(std::array<std::vector<rhino_uuid>, 3> ids, rhino_contents_event stated, Document_origin document) -> Event {
    const auto held = std::make_shared<const std::array<std::vector<rhino_uuid>, 3>>(std::move(ids));
    const auto& [contents, editable, excluded] = *held;
    stated.contents = contents.data();
    stated.editable = editable.data();
    stated.excluded_engines = excluded.data();
    stated.content_count = contents.size();
    stated.editable_count = editable.size();
    stated.excluded_engine_count = excluded.size();
    return {.kind = rhino_event_data_kind_contents, .data = {.contents = stated}, .document = document, .held = held};
}

auto with_texts(const ON_wString& first, const ON_wString& second, std::invocable<const rhino_text&, const rhino_text&> auto make) -> std::optional<Event> {
    const auto held = std::make_shared<values::Text_rows>();
    const auto made = build_from(make, held->try_view(first), held->try_view(second));
    return made ? std::optional{Event{.kind = made->kind, .data = made->data, .document = made->document, .held = held}} : std::nullopt;
}

auto content_event(const CRhRdkContent& content, rhino_content_event change = {}) -> Event {
    change.content = id_of(content);
    return event_of(change, origin_of(content));
}

auto factory_event(const CRhRdkContentFactory& factory) -> Event {
    return event_of(rhino_content_event{.content_type = std::bit_cast<rhino_uuid>(factory.ContentTypeId()), .kind = render::content_kinds.encode(factory.Kind()).value_or(rhino_content_kind_unset)});
}

auto decal_event(const CRhinoObject& object, std::optional<const IRhRdkDecal&> decal = std::nullopt, RDK_DECAL_CRC previous = 0U) -> Event {
    return event_of(rhino_object_event{.object = revision_of(object), .decal = decal.transform(&IRhRdkDecal::CRC).value_or(0U), .previous_decal = previous}, origin_of(object));
}

// --- [DELIVERY]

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

struct Notice {
    std::shared_ptr<const std::vector<Subscription>> listeners;
    Event event;
    rhino_event_flags kind;
    bool headless_application{RhinoApp().IsHeadless()};
    bool main{values::on_main_thread()};

    auto recipients(this const Notice& self [[clang::lifetimebound]], bool immediate) {
        const auto origin = values::held_flags(std::array{
            values::Row{.encoded = rhino_headless_flags_application, .decoded = self.headless_application},
            values::Row{.encoded = rhino_headless_flags_documents, .decoded = self.event.document.headless.value_or(immediate)}
        });
        const bool phase = (immediate_kinds & self.kind) != 0U;
        const auto eligible = immediate && !phase ? std::span<const Subscription>{} : std::span{*self.listeners};
        return eligible | std::views::filter([&self, origin, phase, immediate](const Subscription& subscription) {
            return (phase && subscription.immediate(self.main)) == immediate && subscription.accepts(self.kind, origin, self.event);
        });
    }

    auto send(bool immediate) const -> void {
        const auto encoded = event.raised_as(kind);
        std::ranges::for_each(recipients(immediate), [&encoded](const Subscription& subscription) { subscription.notify(encoded); });
    }
};

class Queue {
public:
    static Queue shared;

    auto enter(bool main) noexcept -> void {
        gate_.run([this, main] noexcept { depth_ += std::size_t{main}; });
    }

    auto leave(bool main) noexcept -> void {
        change([this, main] noexcept { depth_ -= std::size_t{main}; });
    }

    auto post(const Notice& notice) -> void {
        change([this, &notice] { pending_.push_back(notice); });
    }

    auto settle(std::uint32_t document, bool headless) noexcept -> void {
        gate_.run([&] noexcept {
            const auto origins = pending_ | std::views::transform(&Notice::event) | std::views::transform(&Event::document);
            auto matching = origins | std::views::filter([document](const Document_origin& origin) noexcept { return origin.serial == document; });
            std::ranges::for_each(matching, [headless](Document_origin& origin) noexcept { origin.headless = headless; });
        });
    }

private:
    auto change(std::invocable auto edit) -> void {
        const bool due = gate_.run([&] {
            std::invoke(edit);
            const bool ready = !scheduled_ && depth_ == 0UZ && !pending_.empty();
            scheduled_ = scheduled_ || ready;
            return ready;
        });
        auto* const posted = due ? this : nullptr;
        std::ranges::for_each(borrowed(posted),
            [](Queue& held) static noexcept { dispatch_async_f(dispatch_get_main_queue(), &held, [](void* _Nullable context) static noexcept { static_cast<Queue*>(context)->drain(); }); });
    }

    auto drain() noexcept -> void {
        const values::Protected_region region;
        gate_.run([this] noexcept { sending_.swap(depth_ == 0UZ ? pending_ : sending_); });
        std::ranges::for_each(sending_, [](Notice& notice) static noexcept {
            auto& origin = notice.event.document;
            origin.headless = origin.headless.or_else([&origin] { return origin_of(origin.serial).headless; }).value_or(true);
        });
        std::ranges::for_each(sending_, [](const Notice& notice) static noexcept { values::contain([&notice] { notice.send(false); }); });
        sending_.clear();
        change([this] noexcept { scheduled_ = false; });
    }

    std::size_t depth_{};
    std::vector<Notice> pending_{};
    std::vector<Notice> sending_{};
    values::Unfair_lock gate_{};
    bool scheduled_{};
};

[[clang::no_destroy]] constinit Queue Queue::shared{};

}

// --- [WATCHERS]

namespace {

class Watcher : public values::Protected_region::Retire_node, public std::enable_shared_from_this<Watcher> {
public:
    virtual ~Watcher() = default;

    template <std::derived_from<Watcher> Source>
    static auto shared(const std::same_as<ON_UUID> auto&... id) -> std::shared_ptr<Source> {
        [[clang::no_destroy]] static constinit const values::Unfair_lock gate{};
        [[clang::no_destroy]] static std::map<ON_UUID, std::weak_ptr<Source>, std::remove_cv_t<decltype(values::uuid_less)>> sources{};
        return gate.run([&] {
            std::erase_if(sources, [](const auto& entry) static { return entry.second.expired(); });
            return values::shared_while_held(sources[std::array{id..., ON_nil_uuid}.front()], [&] { return std::shared_ptr<Source>{new Source(id...), Release{}}; });
        });
    }

    auto ensure_attached() -> std::expected<void, values::Rhino_error> {
        return attached_ ? std::expected<void, values::Rhino_error>{} : attach().transform([this] { attached_ = true; });
    }

    auto listeners_with(std::optional<const Subscription&> added) const -> std::shared_ptr<const std::vector<Subscription>> {
        const auto current = publication.run([this] noexcept { return listeners_; });
        auto subscriptions = current ? *current | std::views::filter(&Subscription::active) | std::ranges::to<std::vector>() : std::vector<Subscription>{};
        subscriptions.append_range(added);
        return std::make_shared<const std::vector<Subscription>>(std::move(subscriptions));
    }

    auto publish(std::shared_ptr<const std::vector<Subscription>> listeners) noexcept -> std::uint64_t {
        listeners_.swap(listeners);
        const auto kinds = std::ranges::fold_left(*listeners_ | std::views::transform(&Subscription::kinds), std::uint64_t{}, std::bit_or{});
        return wanted_.exchange(kinds, std::memory_order_acq_rel) & ~kinds;
    }

    auto drop_retired() noexcept -> void {
        values::contain([this] {
            auto kept = listeners_with(std::nullopt);
            unobserved(publication.run([&] noexcept { return publish(std::move(kept)); }));
        });
    }

    static inline constinit const values::Unfair_lock publication{};

protected:
    class Callback {
    public:
        explicit Callback(const Watcher& owner) noexcept
            : main_{values::on_main_thread()}, owner_{owner.weak_from_this().lock()} {
            Queue::shared.enter(main_);
        }

        Callback(Callback&&) = delete("a callback counts the frame it is declared in");
        auto operator=(Callback&&) -> Callback& = delete("a callback counts the frame it is declared in");

        ~Callback() noexcept { Queue::shared.leave(main_); }

        auto owner(this const Callback& self [[clang::lifetimebound]]) noexcept -> std::optional<const Watcher&> { return borrowed(self.owner_.get()); }

    private:
        values::Protected_region region_;
        const bool main_;
        const std::shared_ptr<const Watcher> owner_;
    };

    auto interested(rhino_event_flags kind) const noexcept -> bool { return (wanted_.load(std::memory_order_acquire) & kind) != 0U; }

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
            auto made = listeners ? std::optional<Event>{std::invoke(std::move(make))} : std::nullopt;
            const auto published = std::move(made).transform([&](Event&& event) { return Notice{.listeners = std::move(listeners), .event = std::move(event), .kind = kind}; });
            std::ranges::for_each(published, [](const Notice& notice) static {
                auto* const posting = std::ranges::any_of(notice.recipients(false), &Subscription::active) ? &Queue::shared : nullptr;
                values::contain([&] { std::ranges::for_each(borrowed(posting), [&notice](Queue& held) { held.post(notice); }); });
                notice.send(true);
            });
        };
        const auto* const wanted = interested(kind) ? &raise : nullptr;
        std::ranges::for_each(borrowed(wanted), [this](const auto& held) { this->protect(held); });
    }

    auto vote(const CRhinoDoc& document, std::span<std::int32_t> layers, bool quiet) -> std::optional<int>;

private:
    struct Release {
        static auto operator()(Watcher* _Nullable source) noexcept -> void {
            const auto detach = [source] {
                source->detach();
                values::post([source] { values::Protected_region::retire(std::shared_ptr<Watcher>{source}); });
            };
            values::contain([&] { values::on_main_thread() ? detach() : values::post(detach); });
        }
    };

    virtual auto attach() -> std::expected<void, values::Rhino_error> = 0;

    virtual auto detach() noexcept -> void {}

    virtual auto unobserved(std::uint64_t) noexcept -> void {}

    auto receiving(rhino_event_flags kind) const noexcept -> std::shared_ptr<const std::vector<Subscription>> {
        return interested(kind) ? publication.run([this] noexcept { return listeners_; }) : nullptr;
    }

    std::atomic<std::uint64_t> wanted_{0U};
    std::shared_ptr<const std::vector<Subscription>> listeners_{};
    std::shared_ptr<const Watcher> kept_{};
    bool attached_{};
};

auto Watcher::vote(const CRhinoDoc& document, std::span<std::int32_t> layers, bool quiet) -> std::optional<int> {
    const Callback callback{*this};
    const auto listeners = callback.owner().transform([](const Watcher& watcher) static { return watcher.receiving(rhino_event_flags_delete_layer_check); }).value_or(nullptr);
    const auto poll = [&](const std::vector<Subscription>&) {
        const Notice notice{.listeners = listeners, .event = {.document = origin_of(document)}, .kind = rhino_event_flags_delete_layer_check};
        std::vector<std::int32_t> answer(layers.size());
        const rhino_event question{
            .kind = notice.kind,
            .document = notice.event.document.serial,
            .data_kind = rhino_event_data_kind_layer_deletion,
            .data = {.layer_deletion = {.layers = answer.data(), .count = answer.size(), .quiet = quiet, .reserved = {}}}
        };
        return std::ranges::fold_left(notice.recipients(true), std::optional<std::vector<std::int32_t>>{}, [&](auto allowed, const Subscription& subscription) {
            std::ranges::copy(layers, answer.begin());
            const auto narrow = [&] {
                auto& held = allowed ? *allowed : allowed.emplace(std::from_range, layers);
                auto rejected = std::views::indices(layers.size()) | std::views::filter([&](std::size_t index) { return answer[index] != layers[index]; });
                std::ranges::for_each(rejected, [&held](std::size_t index) { held[index] = -1; });
                return std::move(allowed);
            };
            return subscription.ask(question) ? narrow() : std::move(allowed);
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

template <typename Host>
class Sdk_watcher : public Host, public Watcher {
public:
    template <typename... Arguments>
    explicit Sdk_watcher(const Arguments&... arguments)
        : Host(arguments...) {}

private:
    auto attach() -> std::expected<void, values::Rhino_error> final {
        this->Enable(false);
        constexpr Overloaded register_sdk{
            [](CRhinoEventWatcherEx& sdk) static { return require(sdk.Register(), values::Rhino_error::declined); },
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

}

// --- [APPLICATION]

struct Close_observer {
    std::function<void(CRhinoDoc&)> callback;
    std::optional<std::uint32_t> document;

    auto notify(CRhinoDoc& closing) const noexcept -> void {
        const auto serial = closing.RuntimeSerialNumber();
        auto* const observed = document.value_or(serial) == serial ? &closing : nullptr;
        values::contain([&] { std::ranges::for_each(borrowed(observed), std::cref(callback)); });
    }
};

namespace {

auto advance(std::atomic<std::uint64_t>& count) noexcept -> void { count.fetch_add(1U, std::memory_order_relaxed); }

class Application_watcher final : public Sdk_watcher<CRhinoEventWatcher>, public Document_changes {
public:
    Application_watcher()
        : Sdk_watcher{true, true} {}

    // --- [SHAPES]

    auto OnAddObject(CRhinoDoc&, CRhinoObject&) -> void override { advance(shapes); }

    auto OnDeleteObject(CRhinoDoc&, CRhinoObject&) -> void override { advance(shapes); }

    auto OnUnDeleteObject(CRhinoDoc&, CRhinoObject&) -> void override { advance(shapes); }

    auto OnModifyObjectAttributes(CRhinoDoc&, CRhinoObject&, const CRhinoObjectAttributes&) -> void override { advance(shapes); }

    auto OnDocumentPropertiesChanged(CRhinoDoc&) -> void override { advance(shapes); }

    auto LayerTableEvent(layer_event, const CRhinoLayerTable&, int, const ON_Layer*) -> void override { advance(shapes); }

    auto InstanceDefinitionTableEvent(idef_event, const CRhinoInstanceDefinitionTable&, int, const ON_InstanceDefinition*) -> void override { advance(shapes); }

    // --- [LOOKS]

    auto OnAppSettingsChanged(const CRhinoAppSettings&) -> void override { advance(looks); }

    auto LinetypeTableEvent(linetype_event, const CRhinoLinetypeTable&, int, const ON_Linetype*) -> void override { advance(looks); }

    auto LightTableEvent(light_event, const CRhinoLightTable&, int, const ON_Light*) -> void override { advance(looks); }

    auto MaterialTableEvent(material_event, const CRhinoMaterialTable&, int, const ON_Material*) -> void override { advance(looks); }

    auto TextureMappingTableEvent(texture_mapping_event, const CRhinoTextureMappingTable&, int, const ON_TextureMapping*) -> void override { advance(looks); }

    auto DimStyleTableEvent(dimstyle_event, const CRhinoDimStyleTable&, int, const ON_DimStyle*) -> void override { advance(looks); }

    auto HatchPatternTableEvent(hatchpattern_event, const CRhinoHatchPatternTable&, int, const ON_HatchPattern*) -> void override { advance(looks); }

    // --- [NOTIFICATIONS]

    auto OnUpdateObjectMesh(CRhinoDoc& doc, CRhinoObject& object, ON::mesh_type mesh_type) -> void override {
        advance(shapes);
        deliver(rhino_event_flags_update_object_mesh, [&] { return event_of(rhino_object_event{.object = revision_of(object), .mesh_type = static_cast<std::uint32_t>(mesh_type)}, origin_of(doc)); });
    }

    auto DeleteLayerCheck(CRhinoDoc& doc, ON_SimpleArray<int>& layer_index_list, bool quiet) -> int override {
        const auto unchanged = [&] { return CRhinoEventWatcher::DeleteLayerCheck(doc, layer_index_list, quiet); };
        return values::contain(unchanged, [&] {
            const auto answer = vote(doc, layer_index_list, quiet);
            return answer ? *answer : unchanged();
        });
    }

    auto AliasTableEvent(alias_event event, const CRhinoAppAliasList&, int index, const CRhinoCommandAlias* previous) -> void override {
        deliver(rhino_event_flags_alias_table, [&] {
            return magic_enum::enum_cast<rhino_alias_change>(std::to_underlying(event)).and_then([&](rhino_alias_change change) {
                const auto changed = [&](const rhino_text& alias, const rhino_text& macro) {
                    const bool instant = previous != nullptr && previous->IsInstant();
                    return rhino::events::Event{
                        .kind = rhino_event_data_kind_alias,
                        .data = {.alias = {.previous_alias = alias, .previous_macro = macro, .change = change, .index = index, .previous_instant = instant, .reserved = {}}}
                    };
                };
                return previous != nullptr ? with_texts(previous->m_alias, previous->m_macro, changed) : std::optional{changed({}, {})};
            });
        });
    }

    auto OnObjectReplaced(unsigned int document, unsigned int deleted, unsigned int added) -> void override {
        deliver(rhino_event_flags_object_replaced, [&] {
            const auto lookup = [document](unsigned int serial) { return borrowed(CRhinoObject::FromRuntimeSerialNumber(document, serial)); };
            const auto previous = lookup(deleted);
            const auto current = lookup(added);
            const auto live = current.or_else([&] { return previous; }).and_then([](const CRhinoObject& object) static { return borrowed<const CRhinoDoc>(object.Document()); });
            const auto revision = [](std::optional<const CRhinoObject&> object, std::uint32_t serial) static {
                return object.transform(revision_of).value_or(rhino_object_revision{.id = {}, .serial = serial});
            };
            return event_of(rhino_object_event{.object = revision(current, added), .previous = revision(previous, deleted)}, origin_of(live, document));
        });
    }

    auto OnDeselectAllObjects(CRhinoDoc& doc, int count) -> void override {
        deliver(rhino_event_flags_clear_object_selection, [&] { return selection_event({}, {}, origin_of(doc), count); });
    }

    auto OnCloseDocument(CRhinoDoc& doc) -> void override {
        protect([&] {
            Queue::shared.settle(doc.RuntimeSerialNumber(), doc.IsHeadless());
            const auto observers = close_gate_.run([this] { return close_observers_; });
            std::ranges::for_each(observers, [&doc](const std::weak_ptr<const Close_observer>& held) {
                const auto observer = held.lock();
                std::ranges::for_each(borrowed(observer.get()), [&doc](const Close_observer& live) { live.notify(doc); });
            });
        });
    }

    auto observe_close(std::function<void(CRhinoDoc&)> callback, std::optional<std::uint32_t> document) -> std::expected<Close_listener, values::Rhino_error> {
        return ensure_attached().transform([&] {
            Close_listener listener{.observer = std::make_shared<const Close_observer>(std::move(callback), document)};
            close_gate_.run([&] {
                std::erase_if(close_observers_, [](const auto& held) static { return held.expired(); });
                close_observers_.emplace_back(listener.observer);
            });
            return listener;
        });
    }

private:
    std::vector<std::weak_ptr<const Close_observer>> close_observers_{};
    values::Unfair_lock close_gate_{};
};

// --- [NOTIFICATIONS]

auto encode(const CRhinoOnChangeObjectSelectState::CParameters& parameters) -> Event {
    const auto objects = [](const CRhinoObject* const* list, int count) static {
        return values::elements_of(list, values::bounded_count<std::size_t>(count).value_or(0UZ)).value_or(std::span<const CRhinoObject* const>{});
    };
    const auto selected = objects(parameters.m_object_selected_list, parameters.m_object_selected_count);
    const auto deselected = objects(parameters.m_object_deselected_list, parameters.m_object_deselected_count);
    const auto revisions = [](std::span<const CRhinoObject* const> list) static { return list | values::present_objects | std::views::transform(revision_of) | std::ranges::to<std::vector>(); };
    return selection_event(revisions(selected), revisions(deselected), origin_among(std::array{selected, deselected} | std::views::join | values::present_objects));
}

auto encode(const CRhinoDisplayModeSettingsChanged::CParameters& parameters) -> Event { return event_of(std::bit_cast<rhino_uuid>(parameters.m_changed_display_mode_id)); }

auto encode(const CRhinoOnBeforePostReadViewUpdate::CParameters& parameters) -> Event {
    const auto options = borrowed(parameters.m_fro);
    const auto live = options.and_then([](const CRhinoFileReadOptions& stated) static { return borrowed<const CRhinoDoc>(stated.DestinationDocument()); });
    const auto serial = options.transform(&CRhinoFileReadOptions::DestinationDocumentSerialNumber).value_or(CRhinoDoc::NullRuntimeSerialNumber);
    return event_of(rhino_document_event{.merge = options.transform(&CRhinoFileReadOptions::Merge).value_or(false)}, origin_of(live, serial));
}

auto encode(const CRhinoModelessUserInterfaceDocChanged::CParameters& parameters) -> Event {
    return event_of(rhino_document_event{.previous = parameters.m_previous_modeless_ui_rhino_doc_sn}, origin_of(CRhinoDoc::ModelessUserInterfaceDocSerialNumber()));
}

auto encode(const CRhinoTargetDocChanged::CParameters& parameters) -> Event {
    return event_of(rhino_document_event{.previous = parameters.m_previous_target_rhino_doc_sn}, origin_of(CRhinoDoc::TargetDocSerialNumber()));
}

auto encode(const CRhinoUiFileEvent::CParameters& parameters) -> Event {
    return event_of(rhino_toolbar_event{.file = std::bit_cast<rhino_uuid>(parameters.FileId()), .macro = std::bit_cast<rhino_uuid>(parameters.ItemId())});
}

template <typename Notification, rhino_event_flags Kind, const ON_UUID* Identity = nullptr>
class Notification_watcher final : public Sdk_watcher<Notification> {
public:
    explicit Notification_watcher(const ON_UUID& product)
        requires(!std::same_as<Notification, CRhinoModelessUserInterfaceDocChanged> && Identity == nullptr)
        : Sdk_watcher<Notification>{product, true, true} {}

    explicit Notification_watcher(const ON_UUID& product)
        requires std::same_as<Notification, CRhinoModelessUserInterfaceDocChanged>
        : Sdk_watcher<Notification>{product} {}

    explicit Notification_watcher(const ON_UUID& product)
        requires(Identity != nullptr)
        : Sdk_watcher<Notification>{product, *Identity} {}

    auto Notify(const Notification::CParameters& parameters) -> void override {
        this->deliver(Kind, [&] { return encode(parameters); });
    }
};

// --- [RENDERING]

class Rendering_watcher final : public CRhRdkEventWatcher, public Watcher {
public:
    Rendering_watcher()
        : CRhRdkEventWatcher{false} {}

    using CRhRdkEventWatcher::OnContentListClearing;

    // --- [DOCUMENTS]

    auto OnLazyTimer() -> void override {
        deliver(rhino_event_flags_lazy_timer, [] { return Event{}; });
    }

    auto OnUndoRedo(const CRhRdkDocument&, bool) -> void override { advance(changes_->looks); }

    auto OnContentChanged(const CRhRdkContent&, const CRhRdkContent&, RhRdkChangeContext) -> void override { advance(changes_->looks); }

    auto OnRenderingSettingsChanged(const CRhRdkDocument& rdk_document, rendering_info info, const void*) -> void override {
        advance(changes_->looks);
        deliver(rhino_event_flags_rendering_settings_changed, [&] {
            return magic_enum::enum_cast<rhino_rendering_info>(std::to_underlying(info)).and_then([&](rhino_rendering_info setting) {
                return setting == rhino_rendering_info_none ? std::nullopt : std::optional{event_of(rhino_document_event{.setting = setting}, origin_of(rdk_document))};
            });
        });
    }

    auto OnPostEffectSettingsChanged(const CRhRdkDocument& rdk_document, const void*) -> void override {
        deliver(rhino_event_flags_post_effect_settings_changed, [&] { return Event{.document = origin_of(rdk_document)}; });
    }

    auto OnRhinoSettingsChanged(const CRhRdkDocument& rdk_document) -> void override {
        deliver(rhino_event_flags_rhino_settings_changed, [&] { return Event{.document = origin_of(rdk_document)}; });
    }

    auto OnDisplayUpdateBegin() -> void override {
        deliver(rhino_event_flags_display_update_begin, [] { return Event{}; });
    }

    auto OnDisplayUpdateEnded() -> void override {
        deliver(rhino_event_flags_display_update_ended, [] { return Event{}; });
    }

    // --- [CONTENTS]

    auto OnContentRenaming(const CRhRdkContent& content) -> void override { remember_text<rhino_content_text_name>(content); }

    auto OnContentRenamed(const CRhRdkContent& content) -> void override { changed_text<rhino_content_text_name>(content); }

    auto OnContentNotesChanging(const CRhRdkContent& content) -> void override { remember_text<rhino_content_text_notes>(content); }

    auto OnContentNotesChanged(const CRhRdkContent& content) -> void override { changed_text<rhino_content_text_notes>(content); }

    auto OnContentTagsChanging(const CRhRdkContent& content) -> void override { remember_text<rhino_content_text_tags>(content); }

    auto OnContentTagsChanged(const CRhRdkContent& content) -> void override { changed_text<rhino_content_text_tags>(content); }

    auto OnContentDetaching(const CRhRdkDocument&, const CRhRdkContent& content, DetachReason) -> void override { forget_content(content); }

    auto OnContentDetached(const CRhRdkDocument&, const CRhRdkContent& content, DetachReason) -> void override { forget_content(content); }

    auto OnContentListClearing(const CRhRdkDocument& rdk_document, const IRhRdkContentList&) -> void override {
        protect([&] { prior_texts_->erase_document(rdk_document.RhinoDocSerial()); });
    }

    auto OnContentSelection(const CRhRdkContentArray& selected, const CRhRdkContentArray& editable, const UUID& editor) -> void override {
        deliver(rhino_event_flags_content_selection, [&] {
            const auto origin = origin_among(std::array{contents_of(selected), contents_of(editable)} | std::views::join);
            return contents_event({ids_of(selected), ids_of(editable), {}}, {.editor = std::bit_cast<rhino_uuid>(editor)}, origin);
        });
    }

    auto OnContentAutoDeletion(const CRhRdkDocument& rdk_document, const CRhRdkContent& content, AutoDeletionStateChange change) -> void override {
        deliver(rhino_event_flags_content_auto_deletion,
            [&] { return event_of(rhino_content_event{.content = id_of(content), .entering = change == CRhRdkEventWatcher::AutoDeletionStateChange::Enter}, origin_of(rdk_document)); });
    }

    auto OnContentAddedByUser(const CRhRdkDocument& rdk_document, const CRhRdkContentArray& added, bool name_loaded) -> void override {
        deliver(rhino_event_flags_content_added_by_user, [&] { return contents_event({ids_of(added), {}, {}}, {.name_loaded = name_loaded}, origin_of(rdk_document)); });
    }

    auto OnContentFilterChanged(const CRhRdkDocument& rdk_document, const CRhRdkUuidCollection& excluded) -> void override {
        deliver(rhino_event_flags_content_filter_changed, [&] { return contents_event({std::vector<rhino_uuid>{}, {}, ids_of(excluded)}, {}, origin_of(rdk_document)); });
    }

    auto OnContentBlossomBegin(const CRhRdkBasicMaterial& material) -> void override {
        deliver(rhino_event_flags_content_blossom_begin, [&] { return content_event(material); });
    }

    auto OnContentBlossomEnd(const CRhRdkBasicMaterial* blossom) -> void override {
        deliver(rhino_event_flags_content_blossom_end,
            [&] { return borrowed(blossom).transform([](const CRhRdkBasicMaterial& material) static { return content_event(material); }).value_or(event_of(rhino_content_event{})); });
    }

    auto OnContentGroupIdChanged(const CRhRdkContent& content, const UUID& group, const UUID& previous) -> void override {
        deliver(rhino_event_flags_content_group_id_changed, [&] { return content_event(content, {.group = std::bit_cast<rhino_uuid>(group), .previous_group = std::bit_cast<rhino_uuid>(previous)}); });
    }

    // --- [FACTORIES]

    auto OnFactoryAdded(const CRhRdkContentFactory& factory) -> void override {
        deliver(rhino_event_flags_factory_added, [&] { return factory_event(factory); });
    }

    auto OnAllFactoriesAdded() -> void override {
        deliver(rhino_event_flags_all_factories_added, [] { return Event{}; });
    }

    auto OnFactoryDeleting(const CRhRdkContentFactory& factory) -> void override {
        deliver(rhino_event_flags_factory_deleting, [&] { return factory_event(factory); });
    }

    auto OnFactoryDeleted(CRhRdkContent::Kinds deleted) -> void override {
        deliver(rhino_event_flags_factory_deleted,
            [&] { return render::content_kinds.encode(deleted).transform([](rhino_content_kind kind) static { return event_of(rhino_content_event{.kind = kind}); }); });
    }

    // --- [RENDERING]

    auto OnRenderingFinished(const IRhRdkRenderSession& session, bool success) -> void override {
        deliver(rhino_event_flags_rendering_finished,
            [&] { return event_of(rhino_render_event{.session = std::bit_cast<rhino_uuid>(session.RenderSessionId()), .succeeded = success}, origin_of(session.RhinoDocSerialNumber())); });
    }

    auto OnRenderEngineStateChanged(bool busy) -> void override {
        deliver(rhino_event_flags_render_engine_state_changed, [busy] { return event_of(rhino_render_event{.busy = busy}); });
    }

    auto OnCustomEvent(const UUID& code, void*) -> void override {
        const auto kind = code == uuidEventAsynchronousBakingCompleted ? std::optional{rhino_event_flags_asynchronous_baking_completed}
                          : code == uuidEventPostEffectParamChanged    ? std::optional{rhino_event_flags_post_effect_param_changed}
                                                                       : std::nullopt;
        std::ranges::for_each(kind, [this](rhino_event_flags event) { deliver(event, [] static { return Event{}; }); });
    }

    // --- [OBJECTS]

    auto TextureMappingTableEvent(const CRhRdkDocument& rdk_document, const ON_TextureMapping& mapping) -> void override {
        deliver(rhino_event_flags_texture_mapping_table_changed, [&] { return event_of(std::bit_cast<rhino_uuid>(mapping.Id()), origin_of(rdk_document)); });
    }

    auto OnModifyObjectTextureMapping(const CRhRdkDocument& rdk_document, const CRhinoObject& object) -> void override {
        deliver(rhino_event_flags_object_texture_mapping_changed, [&] { return event_of(rhino_object_event{.object = revision_of(object)}, origin_of(rdk_document)); });
    }

    auto OnUserDataTransformed(const CRhinoObject& obj) -> void override {
        deliver(rhino_event_flags_user_data_transformed, [&] { return event_of(rhino_object_event{.object = revision_of(obj)}, origin_of(obj)); });
    }

    auto OnCustomRenderMeshesChanged(const CRhRdkDocument& rdk_document, const CRhinoObject* object, eCRMChanged crmc) -> void override {
        advance(changes_->shapes);
        deliver(rhino_event_flags_custom_render_meshes_changed, [&] {
            return magic_enum::enum_cast<rhino_render_mesh_change>(std::to_underlying(crmc)).transform([&](rhino_render_mesh_change change) {
                return event_of(rhino_object_event{.object = borrowed(object).transform(revision_of).value_or(rhino_object_revision{}), .render_meshes = change}, origin_of(rdk_document));
            });
        });
    }

    auto OnDecalAdded(const CRhinoObject& obj, const IRhRdkDecal& decal) -> void override {
        deliver(rhino_event_flags_decal_changed, [&] { return decal_event(obj, decal); });
    }

    auto OnDecalDeleted(const CRhinoObject& obj, RDK_DECAL_CRC old_decal_crc) -> void override {
        deliver(rhino_event_flags_decal_changed, [&] { return decal_event(obj, std::nullopt, old_decal_crc); });
    }

    auto OnDecalModified(const CRhinoObject& obj, const IRhRdkDecal& decal, RDK_DECAL_CRC old_decal_crc) -> void override {
        deliver(rhino_event_flags_decal_changed, [&] { return decal_event(obj, decal, old_decal_crc); });
    }

private:
    struct Text_key {
        std::array<std::byte, sizeof(ON_UUID)> identity;
        std::uintptr_t address;
        std::thread::id thread;
        std::uint32_t document;
        rhino_content_text field;

        Text_key(const CRhRdkContent& content, rhino_content_text selected)
            : identity{std::bit_cast<decltype(identity)>(content.InstanceId())}, address{address_of(content)}, thread{std::this_thread::get_id()}, document{serial_of(content)}, field{selected} {}

        auto operator<=>(const Text_key&) const -> std::strong_ordering = default;
    };

    struct Prior_texts {
        std::multimap<Text_key, ON_wString> entries{};
        std::uint64_t generation{};
        values::Unfair_lock gate{};

        auto take(const Text_key& key) -> std::optional<ON_wString> {
            return gate.run([&] -> std::optional<ON_wString> {
                const auto [first, last] = entries.equal_range(key);
                return first == last ? std::nullopt : std::optional{std::move(entries.extract(std::prev(last)).mapped())};
            });
        }

        auto take_all() noexcept -> std::multimap<Text_key, ON_wString> {
            return gate.run([this] noexcept {
                ++generation;
                return std::exchange(entries, {});
            });
        }

        auto erase(auto matches) -> void {
            gate.run([&] { std::erase_if(entries, [&matches](const auto& entry) { return std::invoke(matches, entry.first); }); });
        }

        auto erase_document(std::uint32_t document) -> void {
            erase([document](const Text_key& key) { return key.document == document; });
        }
    };

    static auto address_of(const CRhRdkContent& content) noexcept -> std::uintptr_t { return std::bit_cast<std::uintptr_t>(std::addressof(content)); }

    auto unobserved(std::uint64_t kinds) noexcept -> void override {
        const bool stopped = (kinds & rhino_event_flags_content_text_changed) != 0U;
        const auto discarded = stopped ? prior_texts_->take_all() : std::multimap<Text_key, ON_wString>{};
    }

    auto attach() -> std::expected<void, values::Rhino_error> override {
        return on_close_document([texts = prior_texts_](CRhinoDoc& doc) { texts->erase_document(doc.RuntimeSerialNumber()); }).and_then([this](Close_listener listener) {
            auto rollback = boost::scope::make_scope_exit([this] noexcept { values::contain([this] { Enable(false); }); });
            Enable(true);
            return require(IsEnabled(), values::Rhino_error::declined).transform([&] {
                keep();
                close_listener_ = std::move(listener);
                rollback.set_active(false);
            });
        });
    }

    auto forget_content(const CRhRdkContent& content) -> void {
        protect([&] { prior_texts_->erase([address = address_of(content)](const Text_key& key) { return key.address == address; }); });
    }

    template <rhino_content_text Field>
    auto remember_text(const CRhRdkContent& content) -> void {
        protect([&] {
            constexpr auto read = *content_texts.decode(Field);
            const auto generation = prior_texts_->gate.run([this] noexcept { return interested(rhino_event_flags_content_text_changed) ? std::optional{prior_texts_->generation} : std::nullopt; });
            std::ranges::for_each(generation, [&](std::uint64_t started) {
                std::multimap<Text_key, ON_wString> staged{};
                staged.emplace(Text_key{content, Field}, std::invoke(read, content));
                prior_texts_->gate.run([&] {
                    const bool current = prior_texts_->generation == started && interested(rhino_event_flags_content_text_changed);
                    prior_texts_->entries.insert(current ? staged.extract(staged.begin()) : decltype(staged)::node_type{});
                });
            });
        });
    }

    template <rhino_content_text Field>
    auto changed_text(const CRhRdkContent& content) -> void {
        deliver(rhino_event_flags_content_text_changed, [&] {
            return prior_texts_->take(Text_key{content, Field}).and_then([&](const ON_wString& old) {
                constexpr auto read = *content_texts.decode(Field);
                const auto current = std::invoke(read, content);
                const auto changed = [&](const rhino_text& before, const rhino_text& after) { return content_event(content, {.before = before, .after = after, .text = Field}); };
                return old == current ? std::nullopt : with_texts(old, current, changed);
            });
        });
    }

    const std::shared_ptr<Document_changes> changes_{Watcher::shared<Application_watcher>()};
    std::shared_ptr<Prior_texts> prior_texts_{std::make_shared<Prior_texts>()};
    Close_listener close_listener_{};
};

class Render_window_watcher final : public IRhRdkRenderWindow::IEventWatcher, public Watcher {
public:
    explicit Render_window_watcher(const ON_UUID& subject)
        : subject_{subject} {}

    auto OnRenderWindowEvent(Hints hint) -> void override {
        std::ranges::for_each(render_window_events.encode(hint), [this](rhino_event_flags kind) {
            deliver(kind, [this] { return event_of(rhino_render_event{.session = std::bit_cast<rhino_uuid>(subject_)}, document_.load(std::memory_order_acquire)); });
        });
    }

    auto EVF(const wchar_t*, void*) -> void* override { return nullptr; }

    auto open() -> std::expected<void, values::Rhino_error> { return attached() ? require(find_window().has_value(), values::Rhino_error::missing) : ensure_attached(); }

private:
    auto find_window() const -> std::optional<IRhRdkRenderWindow&> {
        const auto window = borrowed(::RhRdkFindRenderWindow(subject_));
        return window && window->RenderSessionId() == subject_ ? window : std::nullopt;
    }

    auto attach() -> std::expected<void, values::Rhino_error> override {
        return data::outcomes::present(find_window(), values::Rhino_error::missing).transform([this](IRhRdkRenderWindow& window) {
            const auto serial = borrowed(window.RenderSession()).transform(&IRhRdkRenderSession::RhinoDocSerialNumber).value_or(CRhinoDoc::NullRuntimeSerialNumber);
            document_.store(origin_of(serial), std::memory_order_release);
            window.RegisterEventWatcher(*this);
        });
    }

    auto detach() noexcept -> void override {
        values::contain([this] {
            const auto window = attached() && RhRdkIsAvailable() ? find_window() : std::nullopt;
            std::ranges::for_each(window, [this](IRhRdkRenderWindow& held) { held.UnregisterEventWatcher(*this); });
        });
    }

    const ON_UUID subject_;
    std::atomic<Document_origin> document_{};
};

// --- [COMPOSITION] ---------------------------------------------------------------------

struct Watch_source {
    std::uint64_t kinds;
    std::shared_ptr<Watcher> (*_Nonnull start)(const ON_UUID&);
};

template <typename Notification, rhino_event_flags Kind, const ON_UUID* Identity = nullptr>
constexpr auto notification() -> Watch_source {
    return {.kinds = Kind, .start = [](const ON_UUID& product) static -> std::shared_ptr<Watcher> { return Watcher::shared<Notification_watcher<Notification, Kind, Identity>>(product); }};
}

constexpr std::array sources{
    notification<CRhinoOnChangeObjectSelectState, rhino_event_flags_change_object_select_state>(),
    notification<CRhinoDisplayModeSettingsChanged, rhino_event_flags_display_mode_written>(),
    notification<CRhinoOnBeforePostReadViewUpdate, rhino_event_flags_before_post_read_view_update>(),
    notification<CRhinoModelessUserInterfaceDocChanged, rhino_event_flags_modeless_user_interface_doc_changed>(),
    notification<CRhinoTargetDocChanged, rhino_event_flags_target_doc_changed>(),
    notification<CRhinoUiFileEvent, rhino_event_flags_ui_file_open, &RHINO_UI_FILE_OPEN_EVENT>(),
    notification<CRhinoUiFileEvent, rhino_event_flags_ui_file_closed, &RHINO_UI_FILE_CLOSED_EVENT>(),
    notification<CRhinoUiFileEvent, rhino_event_flags_ui_file_macro_new, &RHINO_UI_FILE_MACRO_NEW_EVENT>(),
    notification<CRhinoUiFileEvent, rhino_event_flags_ui_file_macro_delete, &RHINO_UI_FILE_MACRO_DELETE_EVENT>(),
    notification<CRhinoUiFileEvent, rhino_event_flags_ui_file_macro_modified, &RHINO_UI_FILE_MACRO_MODIFIED_EVENT>(),
    Watch_source{
        .kinds = kinds_between(rhino_event_flags_update_object_mesh, rhino_event_flags_object_replaced) | rhino_event_flags_clear_object_selection,
        .start = [](const ON_UUID&) static -> std::shared_ptr<Watcher> { return Watcher::shared<Application_watcher>(); }
    },
    Watch_source{.kinds = rendering_kinds, .start = [](const ON_UUID&) static -> std::shared_ptr<Watcher> { return Watcher::shared<Rendering_watcher>(); }}
};

constexpr auto shared_kinds = std::ranges::fold_left(sources | std::views::transform(&Watch_source::kinds), std::uint64_t{}, std::bit_or{});

}

// --- [OPERATIONS] ----------------------------------------------------------------------

struct Watchers::Watch {
    std::shared_ptr<values::Registration<rhino_watch_callbacks>> registration;
    std::vector<std::shared_ptr<Watcher>> sources{};

    explicit Watch(std::shared_ptr<values::Registration<rhino_watch_callbacks>> callbacks) noexcept
        : registration{std::move(callbacks)} {}

    Watch(Watch&&) = delete("a watch retires its registration once");
    auto operator=(Watch&&) -> Watch& = delete("a watch retires its registration once");

    ~Watch() noexcept {
        const values::Protected_region region;
        registration->retire();
        std::ranges::for_each(sources, [](auto& source) static noexcept {
            source->drop_retired();
            values::Protected_region::retire(std::move(source));
        });
    }

    auto attach(std::optional<const ON_UUID&> window, const ON_UUID& product, rhino_event_flags kinds) -> std::expected<void, values::Rhino_error> {
        auto requested = events::sources | std::views::filter([kinds](const Watch_source& source) { return (source.kinds & kinds) != 0U; });
        const auto shared = [&] { return each(requested, [&](const Watch_source& source) { return sources.emplace_back(source.start(product))->ensure_attached(); }); };
        const auto open = [&] {
            auto watcher = Watcher::shared<Render_window_watcher>(*window);
            return watcher->open().transform([&] { sources.push_back(std::move(watcher)); });
        };
        return window ? open() : shared();
    }
};

auto Watchers::application() -> std::shared_ptr<CRhinoEventWatcher> { return Watcher::shared<Application_watcher>(); }

Watchers::Watchers(const ON_UUID& product, std::uint32_t first_pool, std::stop_token closing)
    : closing_{std::move(closing)}, product_{product}, watches_{first_pool} {}

auto Watchers::watch(const rhino_watch& watch, rhino_watch_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error> {
    const auto subject = std::bit_cast<ON_UUID>(watch.subject);
    const auto window = borrowed(ON_UuidIsNil(subject) ? nullptr : &subject);
    const auto raised = window ? render_window_kinds : shared_kinds;
    const auto available = [&] {
        const bool rendering = window || (watch.kinds & rendering_kinds) != 0U;
        return rendering ? render::require_rdk(window ? values::Rhino_error::missing : values::Rhino_error::declined) : all<values::Rhino_error>();
    };
    const bool answerable = watch.delivery != rhino_event_delivery_posted || (watch.kinds & rhino_event_flags_delete_layer_check) == 0U;
    return all(require(watch.kinds != 0U && (watch.kinds & ~raised) == 0U && answerable, values::Rhino_error::invalid),
        values::enumerator_of(watch.delivery),
        values::flag_set_of(watch.headless),
        values::require_main_thread(),
        values::require_callbacks(callbacks))
        .and_then(available)
        .and_then([&] {
            const std::shared_ptr<values::Registration<rhino_watch_callbacks>> registration{
                new values::Registration<rhino_watch_callbacks>{callbacks, closing_}, values::Release_on_main_thread<values::Registration<rhino_watch_callbacks>>{}
            };
            const auto held = std::make_shared<Watch>(registration);
            return held->attach(window, product_, watch.kinds).and_then([&] {
                const Subscription subscription{.watch = watch, .registration = registration};
                auto snapshots = held->sources | std::views::transform([&](const auto& source) { return std::pair{source, source->listeners_with(subscription)}; }) | std::ranges::to<std::vector>();
                return watches_.emplace(held).transform([&](rhino_handle handle) noexcept {
                    Watcher::publication.run([&] noexcept {
                        registration->adopt();
                        std::ranges::for_each(snapshots, [](auto& snapshot) static noexcept { const auto _ = snapshot.first->publish(std::move(snapshot.second)); });
                    });
                    return handle;
                });
            });
        });
}

auto continue_main_loop() -> std::expected<values::Lease, values::Rhino_error> {
    return values::require_main_thread().transform([] static {
        [[clang::no_destroy]] static constinit std::weak_ptr<const void> current{};
        return values::Lease{.held = values::shared_while_held(current, [] static {
            auto loop = values::held_until(&::RhinoDisableContinuousMainLoop);
            static_cast<void>(::RhinoEnableContinuousMainLoop());
            return loop;
        })};
    });
}

auto watch_documents() -> std::expected<std::reference_wrapper<const Document_changes>, values::Rhino_error> {
    return values::require_main_thread().and_then(values::Protected_region::prepare).and_then([] static {
        const auto tables = Watcher::shared<Application_watcher>();
        return tables->ensure_attached().and_then([] static { return RhRdkIsAvailable() ? Watcher::shared<Rendering_watcher>()->ensure_attached() : all<values::Rhino_error>(); }).transform([&tables] {
            return std::cref<Document_changes>(*tables);
        });
    });
}

auto on_close_document(std::function<void(CRhinoDoc&)> callback, std::optional<std::uint32_t> document) -> std::expected<Close_listener, values::Rhino_error> {
    return all(values::require_main_thread(), require(static_cast<bool>(callback), values::Rhino_error::invalid)).and_then(values::Protected_region::prepare).and_then([&] {
        return Watcher::shared<Application_watcher>()->observe_close(std::move(callback), document);
    });
}

}
