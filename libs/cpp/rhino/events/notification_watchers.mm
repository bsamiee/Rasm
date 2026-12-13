#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <algorithm>
#include <bit>
#include <cstddef>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <span>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/status.hpp"
#include "rhino/events/events.h"
#include "rhino/events/watcher.hpp"

namespace rasm::rhino::events {

// --- [CONSTANTS] -----------------------------------------------------------------------

extern const ON_UUID file_open_event __asm__("_RHINO_UI_FILE_OPEN_EVENT");
extern const ON_UUID file_closed_event __asm__("_RHINO_UI_FILE_CLOSED_EVENT");
extern const ON_UUID file_macro_new_event __asm__("_RHINO_UI_FILE_MACRO_NEW_EVENT");
extern const ON_UUID file_macro_delete_event __asm__("_RHINO_UI_FILE_MACRO_DELETE_EVENT");
extern const ON_UUID file_macro_modified_event __asm__("_RHINO_UI_FILE_MACRO_MODIFIED_EVENT");

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto encode(const CRhinoOnChangeObjectSelectState::CParameters& parameters) -> Event {
    const auto objects = [](const CRhinoObject* const* list, int count) {
        return elements_of(list, std::in_range<std::size_t>(count) ? static_cast<std::size_t>(count) : 0U).value_or(std::span<const CRhinoObject* const>{});
    };
    const auto nonnull = std::views::filter([](const CRhinoObject* object) static { return object != nullptr; });
    auto selected = objects(parameters.m_object_selected_list, parameters.m_object_selected_count) | nonnull;
    auto deselected = objects(parameters.m_object_deselected_list, parameters.m_object_deselected_count) | nonnull;
    const auto serials = std::views::transform([](const CRhinoObject* object) static { return object->RuntimeSerialNumber(); });
    const auto* const first = !selected.empty() ? selected.front() : !deselected.empty() ? deselected.front() : nullptr;
    return Event{.document = first == nullptr ? 0U : first->DocumentRuntimeSerialNumber()}.with_groups(&Event::numbers, selected | serials, deselected | serials);
}

auto encode(const CRhinoDisplayModeSettingsChanged::CParameters& parameters) -> Event { return {.id = std::bit_cast<rasm_rhino_uuid>(parameters.m_changed_display_mode_id)}; }

auto encode(const CRhinoOnBeforePostReadViewUpdate::CParameters& parameters) -> Event {
    return {.document = parameters.m_fro == nullptr ? 0U : parameters.m_fro->DestinationDocumentSerialNumber(), .flag = parameters.m_fro != nullptr && parameters.m_fro->Merge()};
}

auto encode(const CRhinoModelessUserInterfaceDocChanged::CParameters& parameters) -> Event { return {.document = parameters.m_previous_modeless_ui_rhino_doc_sn}; }

auto encode(const CRhinoTargetDocChanged::CParameters& parameters) -> Event { return {.document = parameters.m_previous_target_rhino_doc_sn}; }

auto encode(const CRhinoUiFileEvent::CParameters& parameters, const ON_UUID& event_id) -> std::optional<Event> {
    return parameters.EventId() == event_id ? std::optional{Event{.ids = {std::bit_cast<rasm_rhino_uuid>(parameters.ItemId())}, .id = std::bit_cast<rasm_rhino_uuid>(parameters.FileId())}}
                                            : std::nullopt;
}

// --- [SERVICES] ------------------------------------------------------------------------

template <typename Notification>
constexpr bool sdk_headless = !std::same_as<Notification, CRhinoModelessUserInterfaceDocChanged> && !std::same_as<Notification, CRhinoUiFileEvent>;

template <typename Notification, rasm_rhino_event_kind Kind, const ON_UUID*... Identity>
class Notification_watcher final : public Sdk_watcher<Notification> {
public:
    using Sdk_watcher<Notification>::Sdk_watcher;

    auto Notify(const Notification::CParameters& parameters) -> void override {
        this->deliver(
            Kind,
            [&] -> std::optional<Event> {
                return sdk_headless<Notification> || this->allows_headless_application() || !RhinoApp().IsHeadless() ? std::optional<Event>{encode(parameters, *Identity...)} : std::nullopt;
            },
            Kind == rasm_rhino_event_kind_before_post_read_view_update ? Delivery::inline_observers : Delivery::posted);
    }

    auto enable() -> std::expected<void, Refusal> override {
        return require(this->Register(), Refusal::declined).and_then([this] { return Sdk_watcher<Notification>::enable(); });
    }

    auto disable() -> void override {
        this->Enable(false);
        this->Unregister();
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Notification, rasm_rhino_event_kind Kind, const ON_UUID*... Identity>
    requires(sizeof...(Identity) != 0U || !sdk_headless<Notification>)
auto start_notification_watcher(const Watch& watch) -> std::shared_ptr<Watcher> {
    return std::make_shared<Notification_watcher<Notification, Kind, Identity...>>(watch, watch.product, *Identity...);
}

template <typename Notification, rasm_rhino_event_kind Kind>
    requires sdk_headless<Notification>
auto start_notification_watcher(const Watch& watch) -> std::shared_ptr<Watcher> {
    return std::make_shared<Notification_watcher<Notification, Kind>>(
        watch, watch.product, (watch.headless & rasm_rhino_headless_flags_documents) != 0U, (watch.headless & rasm_rhino_headless_flags_application) != 0U);
}

// --- [TABLES] --------------------------------------------------------------------------

constexpr auto notification_sources = Correspondence{
    Row{.encoded = rasm_rhino_event_kind_change_object_select_state, .decoded = start_notification_watcher<CRhinoOnChangeObjectSelectState, rasm_rhino_event_kind_change_object_select_state>},
    Row{.encoded = rasm_rhino_event_kind_display_mode_written, .decoded = start_notification_watcher<CRhinoDisplayModeSettingsChanged, rasm_rhino_event_kind_display_mode_written>},
    Row{.encoded = rasm_rhino_event_kind_before_post_read_view_update, .decoded = start_notification_watcher<CRhinoOnBeforePostReadViewUpdate, rasm_rhino_event_kind_before_post_read_view_update>},
    Row{
        .encoded = rasm_rhino_event_kind_modeless_user_interface_doc_changed,
        .decoded = start_notification_watcher<CRhinoModelessUserInterfaceDocChanged, rasm_rhino_event_kind_modeless_user_interface_doc_changed>,
    },
    Row{.encoded = rasm_rhino_event_kind_target_doc_changed, .decoded = start_notification_watcher<CRhinoTargetDocChanged, rasm_rhino_event_kind_target_doc_changed>},
    Row{.encoded = rasm_rhino_event_kind_ui_file_open, .decoded = start_notification_watcher<CRhinoUiFileEvent, rasm_rhino_event_kind_ui_file_open, &file_open_event>},
    Row{.encoded = rasm_rhino_event_kind_ui_file_closed, .decoded = start_notification_watcher<CRhinoUiFileEvent, rasm_rhino_event_kind_ui_file_closed, &file_closed_event>},
    Row{.encoded = rasm_rhino_event_kind_ui_file_macro_new, .decoded = start_notification_watcher<CRhinoUiFileEvent, rasm_rhino_event_kind_ui_file_macro_new, &file_macro_new_event>},
    Row{.encoded = rasm_rhino_event_kind_ui_file_macro_delete, .decoded = start_notification_watcher<CRhinoUiFileEvent, rasm_rhino_event_kind_ui_file_macro_delete, &file_macro_delete_event>},
    Row{.encoded = rasm_rhino_event_kind_ui_file_macro_modified, .decoded = start_notification_watcher<CRhinoUiFileEvent, rasm_rhino_event_kind_ui_file_macro_modified, &file_macro_modified_event>},
};

}

auto notification_factory(rasm_rhino_event_kind kind) -> std::optional<Watcher_factory> {
    const auto found = notification_sources.decode(kind);
    return found ? std::optional{Watcher_factory{.kinds = bit_for(kind), .make = *found}} : std::nullopt;
}

}
