#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/events/events.h"
#include "rhino/events/watchers.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/identities.h"

namespace rhino::events {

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
        return values::elements_of(list, std::in_range<std::size_t>(count) ? static_cast<std::size_t>(count) : 0U).value_or(std::span<const CRhinoObject* const>{});
    };
    const auto nonnull = std::views::filter([](const CRhinoObject* object) static { return object != nullptr; });
    auto selected = objects(parameters.m_object_selected_list, parameters.m_object_selected_count) | nonnull;
    auto deselected = objects(parameters.m_object_deselected_list, parameters.m_object_deselected_count) | nonnull;
    const auto serials = std::views::transform([](const CRhinoObject* object) static { return object->RuntimeSerialNumber(); });
    const auto ids = std::views::transform([](const CRhinoObject* object) static { return std::bit_cast<rhino_uuid>(object->ModelObjectId()); });
    const auto* const first = !selected.empty() ? selected.front() : !deselected.empty() ? deselected.front() : nullptr;
    return Event{.document = first == nullptr ? 0U : first->DocumentRuntimeSerialNumber()}
        .with_groups(&Event::numbers, selected | serials, deselected | serials)
        .with_groups(&Event::ids, selected | ids, deselected | ids);
}

auto encode(const CRhinoDisplayModeSettingsChanged::CParameters& parameters) -> Event { return {.id = std::bit_cast<rhino_uuid>(parameters.m_changed_display_mode_id)}; }

auto encode(const CRhinoOnBeforePostReadViewUpdate::CParameters& parameters) -> Event {
    return {.document = parameters.m_fro == nullptr ? 0U : parameters.m_fro->DestinationDocumentSerialNumber(), .flag = parameters.m_fro != nullptr && parameters.m_fro->Merge()};
}

auto encode(const CRhinoModelessUserInterfaceDocChanged::CParameters& parameters) -> Event { return {.document = parameters.m_previous_modeless_ui_rhino_doc_sn}; }

auto encode(const CRhinoTargetDocChanged::CParameters& parameters) -> Event { return {.document = parameters.m_previous_target_rhino_doc_sn}; }

auto encode(const CRhinoUiFileEvent::CParameters& parameters, const ON_UUID& event_id) -> std::optional<Event> {
    return parameters.EventId() == event_id ? std::optional{Event{.ids = {std::bit_cast<rhino_uuid>(parameters.ItemId())}, .id = std::bit_cast<rhino_uuid>(parameters.FileId())}} : std::nullopt;
}

// --- [SERVICES] ------------------------------------------------------------------------

template <typename Notification>
constexpr bool sdk_headless = !std::same_as<Notification, CRhinoModelessUserInterfaceDocChanged> && !std::same_as<Notification, CRhinoUiFileEvent>;

template <typename Notification, rhino_event_kind Kind, const ON_UUID*... Identity>
class Notification_watcher final : public Sdk_watcher<Notification> {
public:
    explicit Notification_watcher(const ON_UUID& product)
        requires sdk_headless<Notification>
        : Sdk_watcher<Notification>{bit_for(Kind), product, true, true} {}

    explicit Notification_watcher(const ON_UUID& product)
        requires(!sdk_headless<Notification>)
        : Sdk_watcher<Notification>{bit_for(Kind), product, *Identity...} {}

    auto Notify(const Notification::CParameters& parameters) -> void override {
        this->deliver(Kind, [&] { return encode(parameters, *Identity...); });
    }
};

// --- [TABLES] --------------------------------------------------------------------------

template <typename Notification, rhino_event_kind Kind, const ON_UUID*... Identity>
auto notification(const ON_UUID& product) -> std::shared_ptr<Watcher> {
    return std::make_shared<Notification_watcher<Notification, Kind, Identity...>>(product);
}

constexpr std::array notification_sources{
    notification<CRhinoOnChangeObjectSelectState, rhino_event_kind_change_object_select_state>,
    notification<CRhinoDisplayModeSettingsChanged, rhino_event_kind_display_mode_written>,
    notification<CRhinoOnBeforePostReadViewUpdate, rhino_event_kind_before_post_read_view_update>,
    notification<CRhinoModelessUserInterfaceDocChanged, rhino_event_kind_modeless_user_interface_doc_changed>,
    notification<CRhinoTargetDocChanged, rhino_event_kind_target_doc_changed>,
    notification<CRhinoUiFileEvent, rhino_event_kind_ui_file_open, &file_open_event>,
    notification<CRhinoUiFileEvent, rhino_event_kind_ui_file_closed, &file_closed_event>,
    notification<CRhinoUiFileEvent, rhino_event_kind_ui_file_macro_new, &file_macro_new_event>,
    notification<CRhinoUiFileEvent, rhino_event_kind_ui_file_macro_delete, &file_macro_delete_event>,
    notification<CRhinoUiFileEvent, rhino_event_kind_ui_file_macro_modified, &file_macro_modified_event>
};

}

auto notification_watchers(const ON_UUID& product) -> std::vector<std::shared_ptr<Watcher>> {
    return notification_sources | std::views::transform([&product](auto start) { return start(product); }) | std::ranges::to<std::vector>();
}

}
