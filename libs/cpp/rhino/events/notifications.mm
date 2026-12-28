#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "data/outcomes/borrowed.hpp"
#include "events.h"
#include "rhino/arguments.hpp"
#include "rhino/events.h"
#include "rhino/identities.h"
#include "watchers.hpp"

using data::outcomes::borrowed;

namespace rhino::events {

// --- [VALUES] --------------------------------------------------------------------------

extern "C" {
extern const ON_UUID RHINO_UI_FILE_OPEN_EVENT;
extern const ON_UUID RHINO_UI_FILE_CLOSED_EVENT;
extern const ON_UUID RHINO_UI_FILE_MACRO_NEW_EVENT;
extern const ON_UUID RHINO_UI_FILE_MACRO_DELETE_EVENT;
extern const ON_UUID RHINO_UI_FILE_MACRO_MODIFIED_EVENT;
}

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

auto encode(const CRhinoOnChangeObjectSelectState::CParameters& parameters) -> Event {
    const auto objects = [](const CRhinoObject* const* list, int count) static {
        return values::elements_of(list, values::bounded_count<std::size_t>(count).value_or(0UZ)).value_or(std::span<const CRhinoObject* const>{});
    };
    const auto selected = objects(parameters.m_object_selected_list, parameters.m_object_selected_count);
    const auto deselected = objects(parameters.m_object_deselected_list, parameters.m_object_deselected_count);
    const auto present = std::views::transform(borrowed<const CRhinoObject>) | std::views::join;
    const auto revisions = [&present](std::span<const CRhinoObject* const> list) { return list | present | std::views::transform(revision_of) | std::ranges::to<std::vector>(); };
    std::optional<Document_origin> document;
    std::ranges::for_each(std::array{selected, deselected} | std::views::join | present, [&document](const CRhinoObject& object) {
        const auto unmatched = document && document->serial == object.DocumentRuntimeSerialNumber() ? std::nullopt : std::optional{Document_origin::from(object)};
        std::ranges::for_each(
            unmatched, [&document](Document_origin origin) { document = document.transform([origin](Document_origin held) { return held.combined_with(origin); }).value_or(origin); });
    });
    return {.data = Event_selection{.selected = revisions(selected), .deselected = revisions(deselected)}, .document = document.value_or(Document_origin{})};
}

auto encode(const CRhinoDisplayModeSettingsChanged::CParameters& parameters) -> Event { return {.data = std::bit_cast<rhino_uuid>(parameters.m_changed_display_mode_id)}; }

auto encode_file(std::optional<const CRhinoFileReadOptions&> options, std::uint32_t document) -> Event {
    const auto live = options.transform(&CRhinoFileReadOptions::DestinationDocument).and_then(borrowed<CRhinoDoc>);
    const auto origin = live && live->RuntimeSerialNumber() == document ? Document_origin::from(*live) : Document_origin::from(document);
    return {.data = rhino_document_event{.merge = options.transform(&CRhinoFileReadOptions::Merge).value_or(false)}, .document = origin};
}

auto encode(const CRhinoOnBeforePostReadViewUpdate::CParameters& parameters) -> Event {
    const auto options = borrowed(parameters.m_fro);
    return encode_file(options, options.transform(&CRhinoFileReadOptions::DestinationDocumentSerialNumber).value_or(CRhinoDoc::NullRuntimeSerialNumber));
}

auto encode(const CRhinoOnAfterPostReadViewUpdate::CParameters& parameters, unsigned int document) -> Event { return encode_file(borrowed(parameters.m_fro), document); }

auto encode(const CRhinoModelessUserInterfaceDocChanged::CParameters& parameters) -> Event {
    return {.data = rhino_document_event{.previous = parameters.m_previous_modeless_ui_rhino_doc_sn}, .document = Document_origin::from(CRhinoDoc::ModelessUserInterfaceDocSerialNumber())};
}

auto encode(const CRhinoTargetDocChanged::CParameters& parameters) -> Event {
    return {.data = rhino_document_event{.previous = parameters.m_previous_target_rhino_doc_sn}, .document = Document_origin::from(CRhinoDoc::TargetDocSerialNumber())};
}

auto encode(const CRhinoUiFileEvent::CParameters& parameters) -> Event {
    return {.data = rhino_toolbar_event{.file = std::bit_cast<rhino_uuid>(parameters.FileId()), .macro = std::bit_cast<rhino_uuid>(parameters.ItemId())}};
}

template <typename Notification, rhino_event_flags Kind, const ON_UUID* Identity = nullptr, typename... Prefix>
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

    auto Notify(Prefix... prefix, const Notification::CParameters& parameters) -> void override {
        this->deliver(Kind, [&] { return encode(parameters, prefix...); });
    }
};

}

// --- [COMPOSITION] ---------------------------------------------------------------------

namespace {

template <typename Notification, rhino_event_flags Kind, const ON_UUID* Identity = nullptr, typename... Prefix>
constexpr auto notification() -> Watch_source {
    return {.kinds = Kind, .start = [](const ON_UUID& product) static -> std::shared_ptr<Watcher> { return Watcher::shared<Notification_watcher<Notification, Kind, Identity, Prefix...>>(product); }};
}

}

auto watch_sources() noexcept -> std::span<const Watch_source> {
    static constexpr std::array sources{
        notification<CRhinoOnChangeObjectSelectState, rhino_event_flags_change_object_select_state>(),
        notification<CRhinoDisplayModeSettingsChanged, rhino_event_flags_display_mode_written>(),
        notification<CRhinoOnBeforePostReadViewUpdate, rhino_event_flags_before_post_read_view_update>(),
        notification<CRhinoOnAfterPostReadViewUpdate, rhino_event_flags_after_post_read_view_update, nullptr, unsigned int>(),
        notification<CRhinoModelessUserInterfaceDocChanged, rhino_event_flags_modeless_user_interface_doc_changed>(),
        notification<CRhinoTargetDocChanged, rhino_event_flags_target_doc_changed>(),
        notification<CRhinoUiFileEvent, rhino_event_flags_ui_file_open, &RHINO_UI_FILE_OPEN_EVENT>(),
        notification<CRhinoUiFileEvent, rhino_event_flags_ui_file_closed, &RHINO_UI_FILE_CLOSED_EVENT>(),
        notification<CRhinoUiFileEvent, rhino_event_flags_ui_file_macro_new, &RHINO_UI_FILE_MACRO_NEW_EVENT>(),
        notification<CRhinoUiFileEvent, rhino_event_flags_ui_file_macro_delete, &RHINO_UI_FILE_MACRO_DELETE_EVENT>(),
        notification<CRhinoUiFileEvent, rhino_event_flags_ui_file_macro_modified, &RHINO_UI_FILE_MACRO_MODIFIED_EVENT>(),
        Watch_source{
            .kinds = kinds_between(rhino_event_flags_update_object_mesh, rhino_event_flags_object_replaced) | rhino_event_flags_clear_object_selection | rhino_event_flags_document_closing,
            .start = [](const ON_UUID&) static -> std::shared_ptr<Watcher> { return Watchers::application(); }
        },
        Watch_source{.kinds = rendering_kinds, .start = [](const ON_UUID&) static { return rendering_watcher(); }}
    };
    return sources;
}

}
