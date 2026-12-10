#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <array>
#include <bit>
#include <cstddef>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <span>

#include "rhino/events/events.h"
#include "rhino/events/watcher.hpp"
#include "rhino/runtime/boundary.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/status.hpp"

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
    const std::span selected = objects(parameters.m_object_selected_list, parameters.m_object_selected_count);
    const std::span deselected = objects(parameters.m_object_deselected_list, parameters.m_object_deselected_count);
    const std::span named = selected.empty() ? deselected : selected;
    return {
        .numbers =
            std::array{selected, deselected} | std::views::join | std::views::transform([](const CRhinoObject* object) { return object->RuntimeSerialNumber(); }) | std::ranges::to<std::vector>(),
        .split = selected.size(),
        .document = named.empty() ? 0U : named.front()->DocumentRuntimeSerialNumber(),
    };
}

auto encode(const CRhinoDisplayModeSettingsChanged::CParameters& parameters) -> Event { return {.id = std::bit_cast<rasm_rhino_uuid>(parameters.m_changed_display_mode_id)}; }

auto encode(const CRhinoOnBeforePostReadViewUpdate::CParameters& parameters) -> Event {
    return {.document = parameters.m_fro == nullptr ? 0U : parameters.m_fro->DestinationDocumentSerialNumber(), .flag = parameters.m_fro != nullptr && parameters.m_fro->Merge()};
}

auto encode(const CRhinoModelessUserInterfaceDocChanged::CParameters& parameters) -> Event { return {.document = parameters.m_previous_modeless_ui_rhino_doc_sn}; }

auto encode(const CRhinoTargetDocChanged::CParameters& parameters) -> Event { return {.document = parameters.m_previous_target_rhino_doc_sn}; }

auto encode(const CRhinoUiFileEvent::CParameters& parameters) -> Event {
    return {.ids = {std::bit_cast<rasm_rhino_uuid>(parameters.ItemId())}, .id = std::bit_cast<rasm_rhino_uuid>(parameters.FileId())};
}

// --- [SERVICES] ------------------------------------------------------------------------

template <typename Notification>
class Notification_watcher final : public Sdk_watcher<Notification> {
public:
    using Sdk_watcher<Notification>::Sdk_watcher;

    auto Notify(const Notification::CParameters& parameters) -> void override {
        contain([&] {
            if constexpr (std::same_as<Notification, CRhinoUiFileEvent>) {
                if (parameters.EventId() != this->EventId()) {
                    return;
                }
            }
            if constexpr (!std::constructible_from<Notification, ON_UUID, bool, bool>) {
                if (!this->allows_headless_application() && RhinoApp().IsHeadless()) {
                    return;
                }
            }
            this->deliver(this->kind(), encode(parameters));
        });
    }

protected:
    auto enable(const ON_UUID& subject) -> std::expected<void, Refusal> override {
        return require(ON_UuidIsNil(subject), Refusal::invalid).and_then([this] -> std::expected<void, Refusal> {
            if (!this->Register()) {
                return std::unexpected{Refusal::declined};
            }
            this->Enable(true);
            return require(this->IsEnabled(), Refusal::declined);
        });
    }

    auto disable() -> void override {
        this->Enable(false);
        this->Unregister();
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Notification, const ON_UUID*... Identity>
auto start_notification_watcher(const Watch& watch) -> std::expected<std::shared_ptr<Watcher>, Refusal> {
    if constexpr (sizeof...(Identity) > 0) {
        return std::make_shared<Notification_watcher<Notification>>(watch, watch.product, *Identity...);
    } else if constexpr (std::constructible_from<Notification, ON_UUID, bool, bool>) {
        return std::make_shared<Notification_watcher<Notification>>(watch, watch.product, watch.headless_documents, watch.headless_application);
    } else {
        return std::make_shared<Notification_watcher<Notification>>(watch, watch.product);
    }
}

// --- [TABLES] --------------------------------------------------------------------------

constexpr auto notification_sources = Correspondence{
    Row{.encoded = rasm_rhino_event_kind_change_object_select_state, .decoded = start_notification_watcher<CRhinoOnChangeObjectSelectState>},
    Row{.encoded = rasm_rhino_event_kind_display_mode_settings_changed, .decoded = start_notification_watcher<CRhinoDisplayModeSettingsChanged>},
    Row{.encoded = rasm_rhino_event_kind_before_post_read_view_update, .decoded = start_notification_watcher<CRhinoOnBeforePostReadViewUpdate>},
    Row{.encoded = rasm_rhino_event_kind_modeless_user_interface_doc_changed, .decoded = start_notification_watcher<CRhinoModelessUserInterfaceDocChanged>},
    Row{.encoded = rasm_rhino_event_kind_target_doc_changed, .decoded = start_notification_watcher<CRhinoTargetDocChanged>},
    Row{.encoded = rasm_rhino_event_kind_ui_file_open, .decoded = start_notification_watcher<CRhinoUiFileEvent, &file_open_event>},
    Row{.encoded = rasm_rhino_event_kind_ui_file_closed, .decoded = start_notification_watcher<CRhinoUiFileEvent, &file_closed_event>},
    Row{.encoded = rasm_rhino_event_kind_ui_file_macro_new, .decoded = start_notification_watcher<CRhinoUiFileEvent, &file_macro_new_event>},
    Row{.encoded = rasm_rhino_event_kind_ui_file_macro_delete, .decoded = start_notification_watcher<CRhinoUiFileEvent, &file_macro_delete_event>},
    Row{.encoded = rasm_rhino_event_kind_ui_file_macro_modified, .decoded = start_notification_watcher<CRhinoUiFileEvent, &file_macro_modified_event>},
};

}

auto notification_factory(rasm_rhino_event_kind kind) -> std::optional<Watcher_factory> {
    const std::expected<Watcher_factory, Refusal> found = notification_sources.decode(kind);
    return found ? std::optional{*found} : std::nullopt;
}

}
