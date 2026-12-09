#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/events/events.h"
#include "rhino/events/state.hpp"
#include "rhino/runtime/callbacks.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/main_thread.hpp"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::events {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

template <typename Notification>
class Concrete final : public Notification {
public:
    using Notification::Notification;

    auto Notify(const Notification::CParameters&) -> void override {}
};

template <typename Notification>
concept Headless_aware = std::constructible_from<Concrete<Notification>, ON_UUID, bool, bool>;

}

// --- [CONSTANTS] -----------------------------------------------------------------------

extern const ON_UUID file_open_event __asm__("_RHINO_UI_FILE_OPEN_EVENT");
extern const ON_UUID file_closed_event __asm__("_RHINO_UI_FILE_CLOSED_EVENT");
extern const ON_UUID file_macro_new_event __asm__("_RHINO_UI_FILE_MACRO_NEW_EVENT");
extern const ON_UUID file_macro_delete_event __asm__("_RHINO_UI_FILE_MACRO_DELETE_EVENT");
extern const ON_UUID file_macro_modified_event __asm__("_RHINO_UI_FILE_MACRO_MODIFIED_EVENT");

namespace {

constexpr auto alias_events = Correspondence{
    Row{.encoded = rasm_rhino_alias_event_added, .decoded = CRhinoEventWatcher::alias_added},
    Row{.encoded = rasm_rhino_alias_event_deleted, .decoded = CRhinoEventWatcher::alias_deleted},
    Row{.encoded = rasm_rhino_alias_event_undeleted, .decoded = CRhinoEventWatcher::alias_undeleted},
    Row{.encoded = rasm_rhino_alias_event_modified, .decoded = CRhinoEventWatcher::alias_modified},
    Row{.encoded = rasm_rhino_alias_event_sorted, .decoded = CRhinoEventWatcher::alias_sorted},
    Row{.encoded = rasm_rhino_alias_event_current, .decoded = CRhinoEventWatcher::alias_current},
};

constexpr auto rendering_infos = Correspondence{
    Row{.encoded = rasm_rhino_rendering_info_dithering, .decoded = CRhRdkEventWatcher::ri_dithering},
    Row{.encoded = rasm_rhino_rendering_info_custom_reflective_environment, .decoded = CRhRdkEventWatcher::ri_custom_reflective_env},
    Row{.encoded = rasm_rhino_rendering_info_rhino_settings, .decoded = CRhRdkEventWatcher::ri_rhino_settings},
    Row{.encoded = rasm_rhino_rendering_info_background_environment, .decoded = CRhRdkEventWatcher::ri_background_env},
    Row{.encoded = rasm_rhino_rendering_info_custom_skylight_environment, .decoded = CRhRdkEventWatcher::ri_custom_skylight_env},
    Row{.encoded = rasm_rhino_rendering_info_gamma_linear_workflow, .decoded = CRhRdkEventWatcher::ri_gamma_linear_workflow},
    Row{.encoded = rasm_rhino_rendering_info_post_effects, .decoded = CRhRdkEventWatcher::ri_post_effects},
};

constexpr auto render_mesh_changes = Correspondence{
    Row{.encoded = rasm_rhino_render_mesh_change_single_object, .decoded = CRhRdkEventWatcher::eCRMChanged::kSingleObject},
    Row{.encoded = rasm_rhino_render_mesh_change_whole_document, .decoded = CRhRdkEventWatcher::eCRMChanged::kWholeDocument},
    Row{.encoded = rasm_rhino_render_mesh_change_document_render_meshes, .decoded = CRhRdkEventWatcher::eCRMChanged::kDocumentRenderMeshes},
};

constexpr auto content_kinds = Correspondence{
    Row{.encoded = rasm_rhino_content_kind_unset, .decoded = CRhRdkContent::Kinds::Unset},
    Row{.encoded = rasm_rhino_content_kind_material, .decoded = CRhRdkContent::Kinds::Material},
    Row{.encoded = rasm_rhino_content_kind_environment, .decoded = CRhRdkContent::Kinds::Environment},
    Row{.encoded = rasm_rhino_content_kind_texture, .decoded = CRhRdkContent::Kinds::Texture},
};

}

// --- [MODELS] --------------------------------------------------------------------------

namespace {

struct Watch {
    ON_UUID product;
    rasm_rhino_event_kind kind;
    rasm_rhino_headless_flags headless;

    friend auto operator==(const Watch&, const Watch&) -> bool = default;
};

struct Event {
    // --- [ENCODING]

    std::vector<std::uint32_t> numbers{};
    std::vector<rasm_rhino_uuid> ids{};
    std::vector<std::uint16_t> text{};
    std::size_t split{};
    rasm_rhino_uuid id{};
    std::uint32_t document{};
    std::uint32_t serial{};
    std::uint32_t value{};
    std::uint32_t previous{};
    std::int32_t index{};
    bool flag{};

    auto encode(std::span<std::int32_t> layers) const -> rasm_rhino_event {
        return {
            .ids = ids.data(),
            .numbers = numbers.data(),
            .text = text.data(),
            .layers = layers.data(),
            .id_count = ids.size(),
            .number_count = numbers.size(),
            .text_count = text.size(),
            .layer_count = layers.size(),
            .split = split,
            .id = id,
            .document = document,
            .serial = serial,
            .value = value,
            .previous = previous,
            .index = index,
            .flag = static_cast<std::uint8_t>(flag),
        };
    }

    // --- [DECODING]

    static auto instances(const std::same_as<CRhRdkContentArray> auto&... contents) -> std::vector<rasm_rhino_uuid> {
        std::vector<rasm_rhino_uuid> ids;
        (ids.append_range(contents | std::views::transform([](const CRhRdkContent* content) { return std::bit_cast<rasm_rhino_uuid>(content->InstanceId()); })), ...);
        return ids;
    }

    // --- [CLASSIC]

    static auto of() -> Event { return {}; }

    static auto of(const CRhinoDoc& doc, bool quiet) -> Event { return {.document = doc.RuntimeSerialNumber(), .flag = quiet}; }

    static auto of(const CRhinoDoc& doc, const CRhinoObject& object, ON::mesh_type mesh_type) -> Event {
        return {.document = doc.RuntimeSerialNumber(), .serial = object.RuntimeSerialNumber(), .value = static_cast<std::uint32_t>(mesh_type)};
    }

    static auto of(rasm_rhino_alias_event event, int alias_index) -> Event { return {.value = static_cast<std::uint32_t>(event), .index = alias_index}; }

    static auto of(rasm_rhino_alias_event event, int alias_index, const CRhinoCommandAlias& old_settings) -> Event {
        return {
            .text = std::array{utf16_of(old_settings.m_alias), utf16_of(old_settings.m_macro)} | std::views::join_with(std::uint16_t{0}) | std::ranges::to<std::vector>(),
            .value = static_cast<std::uint32_t>(event),
            .index = alias_index,
            .flag = old_settings.IsInstant(),
        };
    }

    static auto of(unsigned int document, unsigned int deleted, unsigned int added) -> Event { return {.document = document, .serial = added, .previous = deleted}; }

    // --- [NOTIFICATIONS]

    static auto of(const CRhinoOnChangeObjectSelectState::CParameters& parameters) -> Event {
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

    static auto of(const CRhinoDisplayModeSettingsChanged::CParameters& parameters) -> Event { return {.id = std::bit_cast<rasm_rhino_uuid>(parameters.m_changed_display_mode_id)}; }

    static auto of(const CRhinoOnBeforePostReadViewUpdate::CParameters& parameters) -> Event {
        return {.document = parameters.m_fro == nullptr ? 0U : parameters.m_fro->DestinationDocumentSerialNumber(), .flag = parameters.m_fro != nullptr && parameters.m_fro->Merge()};
    }

    static auto of(const CRhinoModelessUserInterfaceDocChanged::CParameters& parameters) -> Event { return {.document = parameters.m_previous_modeless_ui_rhino_doc_sn}; }

    static auto of(const CRhinoTargetDocChanged::CParameters& parameters) -> Event { return {.document = parameters.m_previous_target_rhino_doc_sn}; }

    static auto of(const CRhinoUiFileEvent::CParameters& parameters) -> Event {
        return {.ids = {std::bit_cast<rasm_rhino_uuid>(parameters.ItemId())}, .id = std::bit_cast<rasm_rhino_uuid>(parameters.FileId())};
    }

    // --- [RENDERING]

    static auto of(bool busy) -> Event { return {.flag = busy}; }

    static auto of(rasm_rhino_content_kind kind) -> Event { return {.value = static_cast<std::uint32_t>(kind)}; }

    static auto of(const CRhinoObject& object) -> Event { return {.document = object.DocumentRuntimeSerialNumber(), .serial = object.RuntimeSerialNumber()}; }

    static auto of(const CRhinoObject& object, const IRhRdkDecal& decal) -> Event {
        return {.document = object.DocumentRuntimeSerialNumber(), .serial = object.RuntimeSerialNumber(), .value = decal.CRC()};
    }

    static auto of(const CRhinoObject& object, RDK_DECAL_CRC previous) -> Event {
        return {.document = object.DocumentRuntimeSerialNumber(), .serial = object.RuntimeSerialNumber(), .previous = previous};
    }

    static auto of(const CRhinoObject& object, const IRhRdkDecal& decal, RDK_DECAL_CRC previous) -> Event {
        return {.document = object.DocumentRuntimeSerialNumber(), .serial = object.RuntimeSerialNumber(), .value = decal.CRC(), .previous = previous};
    }

    static auto of(const CRhRdkDocument& rdk_document) -> Event { return {.document = rdk_document.RhinoDocSerial()}; }

    template <typename Enumerator>
        requires std::is_enum_v<Enumerator>
    static auto of(const CRhRdkDocument& rdk_document, Enumerator enumerator) -> Event {
        return {.document = rdk_document.RhinoDocSerial(), .value = static_cast<std::uint32_t>(enumerator)};
    }

    static auto of(const CRhRdkDocument& rdk_document, rasm_rhino_render_mesh_change change, const CRhinoObject& object) -> Event {
        return {.document = rdk_document.RhinoDocSerial(), .serial = object.RuntimeSerialNumber(), .value = static_cast<std::uint32_t>(change)};
    }

    static auto of(const CRhRdkDocument& rdk_document, const CRhRdkUuidCollection& excluded) -> Event {
        CRhRdkUuidCollection walked{excluded};
        walked.ResetIterator();
        Event event{.document = rdk_document.RhinoDocSerial()};
        for (UUID next{}; std::cmp_less(event.ids.size(), walked.Count()) && walked.Next(next);) {
            event.ids.push_back(std::bit_cast<rasm_rhino_uuid>(next));
        }
        return event;
    }

    static auto of(const CRhRdkDocument& rdk_document, const CRhRdkContentArray& added, bool name_loaded) -> Event {
        return {.ids = instances(added), .document = rdk_document.RhinoDocSerial(), .flag = name_loaded};
    }

    static auto of(const CRhRdkDocument& rdk_document, const CRhRdkContent& content, CRhRdkEventWatcher::AutoDeletionStateChange change) -> Event {
        return {
            .id = std::bit_cast<rasm_rhino_uuid>(content.InstanceId()),
            .document = rdk_document.RhinoDocSerial(),
            .flag = change == CRhRdkEventWatcher::AutoDeletionStateChange::Enter,
        };
    }

    static auto of(const CRhRdkContent& content) -> Event { return {.id = std::bit_cast<rasm_rhino_uuid>(content.InstanceId()), .document = CRhinoDoc::RuntimeSerialNumber(content.DocumentAssoc())}; }

    static auto of(const CRhRdkContent& content, const UUID& group, const UUID& previous) -> Event {
        return {
            .ids = {std::bit_cast<rasm_rhino_uuid>(group), std::bit_cast<rasm_rhino_uuid>(previous)},
            .id = std::bit_cast<rasm_rhino_uuid>(content.InstanceId()),
            .document = CRhinoDoc::RuntimeSerialNumber(content.DocumentAssoc()),
        };
    }

    static auto of(const CRhRdkContentArray& selected, const CRhRdkContentArray& editable, const UUID& editor) -> Event {
        return {.ids = instances(selected, editable), .split = std::ranges::size(selected), .id = std::bit_cast<rasm_rhino_uuid>(editor)};
    }

    static auto of(const CRhRdkContentFactory& factory) -> Event {
        return {.id = std::bit_cast<rasm_rhino_uuid>(factory.ContentTypeId()), .value = static_cast<std::uint32_t>(content_kinds.encode(factory.Kind()).value_or(rasm_rhino_content_kind_unset))};
    }

    static auto of(const IRhRdkRenderSession& session, bool success) -> Event {
        return {.id = std::bit_cast<rasm_rhino_uuid>(session.RenderSessionId()), .document = session.RhinoDocSerialNumber(), .flag = success};
    }
};

}

// --- [SERVICES] ------------------------------------------------------------------------

class Watcher {
public:
    // --- [LIFETIME]

    explicit Watcher(const Watch& watch)
        : watch_{watch} {}

    Watcher(const Watcher&) = delete("Rhino calls each watcher at its registered address for the life of the process");
    Watcher(Watcher&&) = delete("Rhino calls each watcher at its registered address for the life of the process");
    auto operator=(const Watcher&) -> Watcher& = delete("Rhino calls each watcher at its registered address for the life of the process");
    auto operator=(Watcher&&) -> Watcher& = delete("Rhino calls each watcher at its registered address for the life of the process");

    virtual ~Watcher();

    // --- [SUBSCRIPTION]

    auto idle_for(const Watch& watch) const -> bool { return !registration_ && watch_ == watch; }

    auto attach(rasm_rhino_event_watcher_callbacks callbacks, const ON_UUID& subject) -> std::expected<void, Refusal> {
        return enable(subject).transform([this, callbacks] {
            registration_.emplace(callbacks);
            epoch_.fetch_add(1U, std::memory_order_relaxed);
        });
    }

    auto detach() -> void {
        epoch_.fetch_add(1U, std::memory_order_relaxed);
        disable();
        registration_.reset();
    }

private:
    virtual auto enable(const ON_UUID& subject) -> std::expected<void, Refusal> = 0;

    virtual auto disable() -> void = 0;

    Watch watch_;
    std::atomic<std::uint64_t> epoch_{0U};
    std::optional<Registration<rasm_rhino_event_watcher_callbacks>> registration_;

    // --- [DELIVERY]

protected:
    auto kind() const -> rasm_rhino_event_kind { return watch_.kind; }

    template <typename... Arguments>
    auto ask(rasm_rhino_event_kind kind, std::span<std::int32_t> layers, const Arguments&... arguments) const -> std::expected<void, Refusal> {
        const std::optional<std::uint64_t> current = epoch_for(kind);
        return require(current && ::RhinoIsMainThread(), Refusal::missing).and_then([&] { return registration_->ask(Event::of(arguments...).encode(layers)); }).and_then([&] {
            return require(epoch_.load(std::memory_order_relaxed) == *current, Refusal::missing);
        });
    }

    template <typename... Arguments>
    auto notify(rasm_rhino_event_kind kind, const Arguments&... arguments) const -> void {
        if (epoch_for(kind) && ::RhinoIsMainThread()) {
            registration_->notify(Event::of(arguments...).encode({}));
        }
    }

    template <typename... Arguments>
    auto deliver(rasm_rhino_event_kind kind, const Arguments&... arguments) const -> void {
        if (const std::optional<std::uint64_t> current = epoch_for(kind); current && !::RhinoIsMainThread()) {
            post([this, posted = *current, event = Event::of(arguments...)] {
                if (epoch_.load(std::memory_order_relaxed) == posted) {
                    registration_->notify(event.encode({}));
                }
            });
        } else {
            notify(kind, arguments...);
        }
    }

private:
    auto epoch_for(rasm_rhino_event_kind kind) const -> std::optional<std::uint64_t> {
        const std::uint64_t current = epoch_.load(std::memory_order_relaxed);
        return kind == watch_.kind && current % 2U == 1U ? std::optional{current} : std::nullopt;
    }
};

Watcher::~Watcher() = default;

namespace {

template <typename Sdk>
class Sdk_watcher : public Sdk, public Watcher {
public:
    template <typename... Arguments>
    explicit Sdk_watcher(const Watch& watch, const Arguments&... arguments)
        : Sdk(arguments...), Watcher{watch} {}

private:
    auto enable(const ON_UUID& subject) -> std::expected<void, Refusal> override {
        return require(ON_UuidIsNil(subject), Refusal::invalid).and_then([this] {
            this->Enable(true);
            return require(this->IsEnabled(), Refusal::declined);
        });
    }

    auto disable() -> void override { this->Enable(false); }
};

class Event_watcher final : public Sdk_watcher<CRhinoEventWatcher> {
public:
    using Sdk_watcher::Sdk_watcher;

    // --- [EVENTS]

    auto OnUpdateObjectMesh(CRhinoDoc& doc, CRhinoObject& object, ON::mesh_type mesh_type) -> void override { deliver(rasm_rhino_event_kind_update_object_mesh, doc, object, mesh_type); }

    auto DeleteLayerCheck(CRhinoDoc& doc, ON_SimpleArray<int>& layer_index_list, bool quiet) -> int override {
        std::vector<std::int32_t> staged = layer_index_list | std::ranges::to<std::vector>();
        if (!ask(rasm_rhino_event_kind_delete_layer_check, staged, doc, quiet)) {
            return CRhinoEventWatcher::DeleteLayerCheck(doc, layer_index_list, quiet);
        }
        if (std::ranges::all_of(staged, [](std::int32_t layer) { return layer < 0; })) {
            return 0;
        }
        if (std::ranges::equal(staged, layer_index_list)) {
            return 1;
        }
        std::ranges::copy(staged, layer_index_list.begin());
        return 2;
    }

    auto AliasTableEvent(alias_event event, const CRhinoAppAliasList&, int alias_index, const CRhinoCommandAlias* old_settings) -> void override {
        const std::optional<rasm_rhino_alias_event> encoded = alias_events.encode(event);
        if (encoded && old_settings != nullptr) {
            deliver(rasm_rhino_event_kind_alias_table, *encoded, alias_index, *old_settings);
        } else if (encoded) {
            deliver(rasm_rhino_event_kind_alias_table, *encoded, alias_index);
        }
    }

    auto OnObjectReplaced(unsigned int rhino_doc_serial_number, unsigned int deleted_object_sn, unsigned int added_object_sn) -> void override {
        deliver(rasm_rhino_event_kind_object_replaced, rhino_doc_serial_number, deleted_object_sn, added_object_sn);
    }
};

class Rdk_event_watcher final : public Sdk_watcher<CRhRdkEventWatcher> {
public:
    Rdk_event_watcher(const Watch& watch, std::optional<ON_UUID> custom)
        : Sdk_watcher{watch, false}, custom_{custom} {}

    // --- [DOCUMENTS]

    auto OnLazyTimer() -> void override { deliver(rasm_rhino_event_kind_lazy_timer); }

    auto OnRenderingSettingsChanged(const CRhRdkDocument& rdk_document, rendering_info info, const void*) -> void override {
        if (const std::optional<rasm_rhino_rendering_info> encoded = rendering_infos.encode(info)) {
            deliver(rasm_rhino_event_kind_rendering_settings_changed, rdk_document, *encoded);
        }
    }

    auto OnRhinoSettingsChanged(const CRhRdkDocument& rdk_document) -> void override { deliver(rasm_rhino_event_kind_rhino_settings_changed, rdk_document); }

    auto OnDisplayUpdateBegin() -> void override { deliver(rasm_rhino_event_kind_display_update_begin); }

    auto OnDisplayUpdateEnded() -> void override { deliver(rasm_rhino_event_kind_display_update_ended); }

    // --- [CONTENTS]

    auto OnContentRenaming(const CRhRdkContent& content) -> void override { notify(rasm_rhino_event_kind_content_renaming, content); }

    auto OnContentNotesChanging(const CRhRdkContent& content) -> void override { notify(rasm_rhino_event_kind_content_notes_changing, content); }

    auto OnContentNotesChanged(const CRhRdkContent& content) -> void override { deliver(rasm_rhino_event_kind_content_notes_changed, content); }

    auto OnContentTagsChanging(const CRhRdkContent& content) -> void override { notify(rasm_rhino_event_kind_content_tags_changing, content); }

    auto OnContentTagsChanged(const CRhRdkContent& content) -> void override { deliver(rasm_rhino_event_kind_content_tags_changed, content); }

    auto OnContentSelection(const CRhRdkContentArray& selected, const CRhRdkContentArray& editable, const UUID& editor) -> void override {
        deliver(rasm_rhino_event_kind_content_selection, selected, editable, editor);
    }

    auto OnContentAutoDeletion(const CRhRdkDocument& rdk_document, const CRhRdkContent& content, AutoDeletionStateChange change) -> void override {
        deliver(rasm_rhino_event_kind_content_auto_deletion, rdk_document, content, change);
    }

    auto OnContentAddedByUser(const CRhRdkDocument& rdk_document, const CRhRdkContentArray& added, bool name_loaded) -> void override {
        deliver(rasm_rhino_event_kind_content_added_by_user, rdk_document, added, name_loaded);
    }

    auto OnContentFilterChanged(const CRhRdkDocument& rdk_document, const CRhRdkUuidCollection& excluded) -> void override {
        deliver(rasm_rhino_event_kind_content_filter_changed, rdk_document, excluded);
    }

    auto OnContentBlossomBegin(const CRhRdkBasicMaterial& material) -> void override { notify(rasm_rhino_event_kind_content_blossom_begin, material); }

    auto OnContentBlossomEnd(const CRhRdkBasicMaterial* blossom) -> void override {
        if (blossom != nullptr) {
            deliver(rasm_rhino_event_kind_content_blossom_end, *blossom);
        } else {
            deliver(rasm_rhino_event_kind_content_blossom_end);
        }
    }

    auto OnContentGroupIdChanged(const CRhRdkContent& content, const UUID& group, const UUID& previous) -> void override {
        deliver(rasm_rhino_event_kind_content_group_id_changed, content, group, previous);
    }

    // --- [FACTORIES]

    auto OnFactoryAdded(const CRhRdkContentFactory& factory) -> void override { deliver(rasm_rhino_event_kind_factory_added, factory); }

    auto OnAllFactoriesAdded() -> void override { deliver(rasm_rhino_event_kind_all_factories_added); }

    auto OnFactoryDeleting(const CRhRdkContentFactory& factory) -> void override { notify(rasm_rhino_event_kind_factory_deleting, factory); }

    auto OnFactoryDeleted(CRhRdkContent::Kinds deleted) -> void override {
        if (const std::optional<rasm_rhino_content_kind> encoded = content_kinds.encode(deleted)) {
            deliver(rasm_rhino_event_kind_factory_deleted, *encoded);
        }
    }

    // --- [RENDERING]

    auto OnRenderingFinished(const IRhRdkRenderSession& session, bool success) -> void override { deliver(rasm_rhino_event_kind_rendering_finished, session, success); }

    auto OnRenderEngineStateChanged(bool busy) -> void override { deliver(rasm_rhino_event_kind_render_engine_state_changed, busy); }

    auto OnCustomEvent(const UUID& code, void*) -> void override {
        if (custom_ == code) {
            deliver(kind());
        }
    }

    // --- [OBJECTS]

    auto OnUserDataTransformed(const CRhinoObject& obj) -> void override { deliver(rasm_rhino_event_kind_user_data_transformed, obj); }

    auto OnCustomRenderMeshesChanged(const CRhRdkDocument& rdk_document, const CRhinoObject* object, eCRMChanged crmc) -> void override {
        const std::optional<rasm_rhino_render_mesh_change> encoded = render_mesh_changes.encode(crmc);
        if (encoded && object != nullptr) {
            deliver(rasm_rhino_event_kind_custom_render_meshes_changed, rdk_document, *encoded, *object);
        } else if (encoded) {
            deliver(rasm_rhino_event_kind_custom_render_meshes_changed, rdk_document, *encoded);
        }
    }

    auto OnDecalAdded(const CRhinoObject& obj, const IRhRdkDecal& decal) -> void override { deliver(rasm_rhino_event_kind_decal_changed, obj, decal); }

    auto OnDecalDeleted(const CRhinoObject& obj, RDK_DECAL_CRC old_decal_crc) -> void override { deliver(rasm_rhino_event_kind_decal_changed, obj, old_decal_crc); }

    auto OnDecalModified(const CRhinoObject& obj, const IRhRdkDecal& decal, RDK_DECAL_CRC old_decal_crc) -> void override { deliver(rasm_rhino_event_kind_decal_changed, obj, decal, old_decal_crc); }

private:
    std::optional<ON_UUID> custom_;
};

template <typename Notification>
class Notification_watcher final : public Sdk_watcher<Notification> {
public:
    using Sdk_watcher<Notification>::Sdk_watcher;

    auto Notify(const Notification::CParameters& parameters) -> void override { this->deliver(this->kind(), parameters); }
};

template <>
auto Notification_watcher<CRhinoOnBeforePostReadViewUpdate>::Notify(const CParameters& parameters) -> void {
    notify(kind(), parameters);
}

template <>
auto Notification_watcher<CRhinoUiFileEvent>::Notify(const CParameters& parameters) -> void {
    if (parameters.EventId() == EventId()) {
        deliver(kind(), parameters);
    }
}

class Render_window_watcher final : public IRhRdkRenderWindow::IEventWatcher, public Watcher {
public:
    Render_window_watcher(const Watch& watch, Hints hint)
        : Watcher{watch}, hint_{hint} {}

    // --- [EVENTS]

    auto OnRenderWindowEvent(Hints hint) -> void override {
        if (hint == hint_) {
            deliver(kind());
        }
    }

    auto EVF(const wchar_t*, void*) -> void* override { return nullptr; }

private:
    auto enable(const ON_UUID& subject) -> std::expected<void, Refusal> override {
        return present(::RhRdkFindRenderWindow(subject), Refusal::missing).transform([this, &subject](IRhRdkRenderWindow& window) {
            window.RegisterEventWatcher(*this);
            session_ = subject;
        });
    }

    auto disable() -> void override {
        if (IRhRdkRenderWindow* const window = ::RhRdkFindRenderWindow(session_); window != nullptr) {
            window->UnregisterEventWatcher(*this);
        }
    }

    Hints hint_;
    ON_UUID session_{};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [STARTS]

auto start_event_watcher(const Watch& watch) -> std::expected<std::unique_ptr<Watcher>, Refusal> {
    auto made = std::make_unique<Event_watcher>(
        watch, magic_enum::enum_flags_test(watch.headless, rasm_rhino_headless_flags_documents), magic_enum::enum_flags_test(watch.headless, rasm_rhino_headless_flags_application));
    made->Register();
    return made;
}

template <typename Notification, const ON_UUID*... Identity>
auto start_notification_watcher(const Watch& watch) -> std::expected<std::unique_ptr<Watcher>, Refusal> {
    std::unique_ptr<Notification_watcher<Notification>> made = [&watch] {
        if constexpr (sizeof...(Identity) != 0U) {
            return std::make_unique<Notification_watcher<Notification>>(watch, watch.product, *Identity...);
        } else if constexpr (Headless_aware<Notification>) {
            return std::make_unique<Notification_watcher<Notification>>(watch,
                                                                        watch.product,
                                                                        magic_enum::enum_flags_test(watch.headless, rasm_rhino_headless_flags_documents),
                                                                        magic_enum::enum_flags_test(watch.headless, rasm_rhino_headless_flags_application));
        } else {
            return std::make_unique<Notification_watcher<Notification>>(watch, watch.product);
        }
    }();
    return require(made->Register(), Refusal::declined).transform([&made] -> std::unique_ptr<Watcher> { return std::move(made); });
}

template <const ON_UUID*... Custom>
auto start_rdk_event_watcher(const Watch& watch) -> std::expected<std::unique_ptr<Watcher>, Refusal> {
    return std::make_unique<Rdk_event_watcher>(watch, std::optional<ON_UUID>{*Custom...});
}

template <IRhRdkRenderWindow::IEventWatcher::Hints Hint>
auto start_render_window_watcher(const Watch& watch) -> std::expected<std::unique_ptr<Watcher>, Refusal> {
    return std::make_unique<Render_window_watcher>(watch, Hint);
}

// --- [SOURCES]

constexpr auto sources = Correspondence{
    Row{.encoded = rasm_rhino_event_kind_update_object_mesh, .decoded = start_event_watcher},
    Row{.encoded = rasm_rhino_event_kind_delete_layer_check, .decoded = start_event_watcher},
    Row{.encoded = rasm_rhino_event_kind_alias_table, .decoded = start_event_watcher},
    Row{.encoded = rasm_rhino_event_kind_object_replaced, .decoded = start_event_watcher},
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
    Row{.encoded = rasm_rhino_event_kind_lazy_timer, .decoded = start_rdk_event_watcher<>},
    Row{.encoded = rasm_rhino_event_kind_rendering_settings_changed, .decoded = start_rdk_event_watcher<>},
    Row{.encoded = rasm_rhino_event_kind_display_update_begin, .decoded = start_rdk_event_watcher<>},
    Row{.encoded = rasm_rhino_event_kind_display_update_ended, .decoded = start_rdk_event_watcher<>},
    Row{.encoded = rasm_rhino_event_kind_user_data_transformed, .decoded = start_rdk_event_watcher<>},
    Row{.encoded = rasm_rhino_event_kind_content_renaming, .decoded = start_rdk_event_watcher<>},
    Row{.encoded = rasm_rhino_event_kind_content_notes_changing, .decoded = start_rdk_event_watcher<>},
    Row{.encoded = rasm_rhino_event_kind_content_notes_changed, .decoded = start_rdk_event_watcher<>},
    Row{.encoded = rasm_rhino_event_kind_content_tags_changing, .decoded = start_rdk_event_watcher<>},
    Row{.encoded = rasm_rhino_event_kind_content_tags_changed, .decoded = start_rdk_event_watcher<>},
    Row{.encoded = rasm_rhino_event_kind_content_selection, .decoded = start_rdk_event_watcher<>},
    Row{.encoded = rasm_rhino_event_kind_content_auto_deletion, .decoded = start_rdk_event_watcher<>},
    Row{.encoded = rasm_rhino_event_kind_content_added_by_user, .decoded = start_rdk_event_watcher<>},
    Row{.encoded = rasm_rhino_event_kind_content_filter_changed, .decoded = start_rdk_event_watcher<>},
    Row{.encoded = rasm_rhino_event_kind_content_blossom_begin, .decoded = start_rdk_event_watcher<>},
    Row{.encoded = rasm_rhino_event_kind_content_blossom_end, .decoded = start_rdk_event_watcher<>},
    Row{.encoded = rasm_rhino_event_kind_content_group_id_changed, .decoded = start_rdk_event_watcher<>},
    Row{.encoded = rasm_rhino_event_kind_factory_added, .decoded = start_rdk_event_watcher<>},
    Row{.encoded = rasm_rhino_event_kind_all_factories_added, .decoded = start_rdk_event_watcher<>},
    Row{.encoded = rasm_rhino_event_kind_factory_deleting, .decoded = start_rdk_event_watcher<>},
    Row{.encoded = rasm_rhino_event_kind_factory_deleted, .decoded = start_rdk_event_watcher<>},
    Row{.encoded = rasm_rhino_event_kind_rhino_settings_changed, .decoded = start_rdk_event_watcher<>},
    Row{.encoded = rasm_rhino_event_kind_rendering_finished, .decoded = start_rdk_event_watcher<>},
    Row{.encoded = rasm_rhino_event_kind_render_engine_state_changed, .decoded = start_rdk_event_watcher<>},
    Row{.encoded = rasm_rhino_event_kind_custom_render_meshes_changed, .decoded = start_rdk_event_watcher<>},
    Row{.encoded = rasm_rhino_event_kind_decal_changed, .decoded = start_rdk_event_watcher<>},
    Row{.encoded = rasm_rhino_event_kind_asynchronous_baking_completed, .decoded = start_rdk_event_watcher<&uuidEventAsynchronousBakingCompleted>},
    Row{.encoded = rasm_rhino_event_kind_post_effect_param_changed, .decoded = start_rdk_event_watcher<&uuidEventPostEffectParamChanged>},
    Row{.encoded = rasm_rhino_event_kind_render_window_channel, .decoded = start_render_window_watcher<IRhRdkRenderWindow::IEventWatcher::Hints::Channel>},
    Row{.encoded = rasm_rhino_event_kind_render_window_session_state, .decoded = start_render_window_watcher<IRhRdkRenderWindow::IEventWatcher::Hints::SessionState>},
    Row{.encoded = rasm_rhino_event_kind_render_window_post_effect_progress, .decoded = start_render_window_watcher<IRhRdkRenderWindow::IEventWatcher::Hints::PostEffectProgress>},
    Row{.encoded = rasm_rhino_event_kind_render_window_histogram, .decoded = start_render_window_watcher<IRhRdkRenderWindow::IEventWatcher::Hints::Histogram>},
    Row{.encoded = rasm_rhino_event_kind_render_window_post_effect_on_off, .decoded = start_render_window_watcher<IRhRdkRenderWindow::IEventWatcher::Hints::PostEffectOnOff>},
};

static_assert(std::ranges::equal(sources.rows, magic_enum::enum_values<rasm_rhino_event_kind>(), {}, [](const auto& row) { return row.encoded; }));

}

// --- [STATE]

State::State(const ON_UUID& product, std::uint32_t serial)
    : product_{product}, subscriptions_{serial} {
    if (watchers == nullptr) {
        watchers = std::make_unique<std::vector<std::unique_ptr<Watcher>>>().release();
    }
}

State::~State() {
    for (const auto entry : subscriptions_.entries()) {
        (*watchers)[entry.value.get()]->detach();
    }
}

auto State::watch(rasm_rhino_event_kind kind, rasm_rhino_headless_flags headless, const ON_UUID& subject, rasm_rhino_event_watcher_callbacks callbacks) -> std::expected<rasm_rhino_handle, Refusal> {
    return flag_set_of(headless)
        .and_then([this, kind](rasm_rhino_headless_flags flags) -> std::expected<std::size_t, Refusal> {
            const Watch watch{.product = product_, .kind = kind, .headless = flags};
            const auto idle = std::ranges::find_if(*watchers, [&watch](const std::unique_ptr<Watcher>& watcher) { return watcher->idle_for(watch); });
            if (idle != watchers->end()) {
                return static_cast<std::size_t>(idle - watchers->begin());
            }
            return sources.decode(kind).and_then([&watch](auto start) { return start(watch); }).transform([](std::unique_ptr<Watcher> started) {
                watchers->push_back(std::move(started));
                return watchers->size() - 1U;
            });
        })
        .and_then([this, &subject, callbacks](std::size_t index) {
            return subscriptions_.add([&subject, callbacks, index](rasm_rhino_handle) { return (*watchers)[index]->attach(callbacks, subject).transform([index] { return index; }); });
        });
}

auto State::release(rasm_rhino_handle handle) -> std::expected<void, Refusal> {
    return subscriptions_.take(handle).transform([](std::size_t index) { (*watchers)[index]->detach(); });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_events_watcher_register(rasm_rhino_session* session,
                                                                rasm_rhino_event_kind kind,
                                                                rasm_rhino_headless_flags headless,
                                                                rasm_rhino_uuid subject,
                                                                rasm_rhino_event_watcher_callbacks callbacks,
                                                                rasm_rhino_handle* handle) noexcept {
    return status_of(session->events->watch(kind, headless, std::bit_cast<ON_UUID>(subject), callbacks), *handle);
}

}
