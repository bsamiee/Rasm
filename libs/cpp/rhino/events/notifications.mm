#include <algorithm>
#include <bit>
#include <concepts>
#include <cstddef>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "rhino/events/events.h"
#include "rhino/events/watchers.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/identities.h"

namespace rhino::events {

// --- [CONSTANTS] -----------------------------------------------------------------------

extern "C" {
extern const ON_UUID RHINO_UI_FILE_OPEN_EVENT;
extern const ON_UUID RHINO_UI_FILE_CLOSED_EVENT;
extern const ON_UUID RHINO_UI_FILE_MACRO_NEW_EVENT;
extern const ON_UUID RHINO_UI_FILE_MACRO_DELETE_EVENT;
extern const ON_UUID RHINO_UI_FILE_MACRO_MODIFIED_EVENT;
}

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto encode(const CRhinoOnChangeObjectSelectState::CParameters& parameters) -> Event {
    const auto objects = [](const CRhinoObject* const* list, int count) static {
        return values::elements_of(list, values::bounded_count<std::size_t>(count).value_or(0UZ)).value_or(std::span<const CRhinoObject* const>{});
    };
    const auto selected = objects(parameters.m_object_selected_list, parameters.m_object_selected_count);
    const auto deselected = objects(parameters.m_object_deselected_list, parameters.m_object_deselected_count);
    const auto present = std::views::transform(values::borrowed<const CRhinoObject>) | std::views::join;
    auto changed = std::views::concat(selected, deselected) | present;
    const auto first = changed.begin();
    Event event{.document = first == changed.end() ? CRhinoDoc::NullRuntimeSerialNumber : (*first).DocumentRuntimeSerialNumber()};
    const auto count = selected.size() + deselected.size();
    event.numbers.reserve(count);
    event.ids.reserve(count);
    const auto append = [&event](const CRhinoObject& object) {
        event.numbers.push_back(object.RuntimeSerialNumber());
        event.ids.push_back(std::bit_cast<rhino_uuid>(object.ModelObjectId()));
    };
    std::ranges::for_each(selected | present, append);
    event.split = event.ids.size();
    std::ranges::for_each(deselected | present, append);
    return event;
}

auto encode(const CRhinoDisplayModeSettingsChanged::CParameters& parameters) -> Event { return {.id = std::bit_cast<rhino_uuid>(parameters.m_changed_display_mode_id)}; }

auto encode(const CRhinoOnBeforePostReadViewUpdate::CParameters& parameters) -> Event {
    return {.document = parameters.m_fro == nullptr ? 0U : parameters.m_fro->DestinationDocumentSerialNumber(), .flag = parameters.m_fro != nullptr && parameters.m_fro->Merge()};
}

auto encode(const CRhinoModelessUserInterfaceDocChanged::CParameters& parameters) -> Event { return {.document = parameters.m_previous_modeless_ui_rhino_doc_sn, .headless_document = false}; }

auto encode(const CRhinoTargetDocChanged::CParameters& parameters) -> Event { return {.document = parameters.m_previous_target_rhino_doc_sn, .headless_document = false}; }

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
        : Sdk_watcher<Notification>{product, true, true} {}

    explicit Notification_watcher(const ON_UUID& product)
        requires(!sdk_headless<Notification>)
        : Sdk_watcher<Notification>{product, *Identity...} {}

    auto Notify(const Notification::CParameters& parameters) -> void override {
        this->deliver(Kind, [&] { return encode(parameters, *Identity...); });
    }
};

// --- [TABLES] --------------------------------------------------------------------------

template <typename Notification, rhino_event_kind Kind, const ON_UUID*... Identity>
auto notification() -> Watch_source {
    return {.kinds = bit_for(Kind), .start = [](const ON_UUID& product) static -> std::shared_ptr<Watcher> { return Watcher::shared<Notification_watcher<Notification, Kind, Identity...>>(product); }};
}

}

auto watch_sources() -> std::vector<Watch_source> {
    return {
        notification<CRhinoOnChangeObjectSelectState, rhino_event_kind_change_object_select_state>(),
        notification<CRhinoDisplayModeSettingsChanged, rhino_event_kind_display_mode_written>(),
        notification<CRhinoOnBeforePostReadViewUpdate, rhino_event_kind_before_post_read_view_update>(),
        notification<CRhinoModelessUserInterfaceDocChanged, rhino_event_kind_modeless_user_interface_doc_changed>(),
        notification<CRhinoTargetDocChanged, rhino_event_kind_target_doc_changed>(),
        notification<CRhinoUiFileEvent, rhino_event_kind_ui_file_open, &RHINO_UI_FILE_OPEN_EVENT>(),
        notification<CRhinoUiFileEvent, rhino_event_kind_ui_file_closed, &RHINO_UI_FILE_CLOSED_EVENT>(),
        notification<CRhinoUiFileEvent, rhino_event_kind_ui_file_macro_new, &RHINO_UI_FILE_MACRO_NEW_EVENT>(),
        notification<CRhinoUiFileEvent, rhino_event_kind_ui_file_macro_delete, &RHINO_UI_FILE_MACRO_DELETE_EVENT>(),
        notification<CRhinoUiFileEvent, rhino_event_kind_ui_file_macro_modified, &RHINO_UI_FILE_MACRO_MODIFIED_EVENT>(),
        {.kinds = application_kinds, .start = [](const ON_UUID&) static -> std::shared_ptr<Watcher> { return Watchers::application(); }},
        {.kinds = rendering_kinds, .start = [](const ON_UUID&) static { return rendering_watcher(); }}
    };
}

}
