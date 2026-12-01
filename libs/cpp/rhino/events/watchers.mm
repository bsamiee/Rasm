#include <CoreFoundation/CoreFoundation.h>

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
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/events/events.h"
#include "rhino/events/state.hpp"
#include "rhino/runtime/callbacks.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::events {

// --- [TYPES] ---------------------------------------------------------------------------

using Start = auto (*)(const Watch& watch) -> std::expected<std::reference_wrapper<Watcher>, Refusal>;

namespace {

template <typename Notification>
class Concrete final : public Notification {
public:
    using Notification::Notification;

    void Notify(const Notification::CParameters&) override {}
};

template <typename Notification>
concept HeadlessAware = std::constructible_from<Concrete<Notification>, ON_UUID, bool, bool>;

}

// --- [CONSTANTS] -----------------------------------------------------------------------

extern const ON_UUID file_open_event __asm__("_RHINO_UI_FILE_OPEN_EVENT");
extern const ON_UUID file_closed_event __asm__("_RHINO_UI_FILE_CLOSED_EVENT");
extern const ON_UUID file_macro_new_event __asm__("_RHINO_UI_FILE_MACRO_NEW_EVENT");
extern const ON_UUID file_macro_delete_event __asm__("_RHINO_UI_FILE_MACRO_DELETE_EVENT");
extern const ON_UUID file_macro_modified_event __asm__("_RHINO_UI_FILE_MACRO_MODIFIED_EVENT");

namespace {

constexpr auto alias_events = Correspondence{
    Row{.encoded = RasmRhinoAliasEventAdded, .decoded = CRhinoEventWatcher::alias_added},
    Row{.encoded = RasmRhinoAliasEventDeleted, .decoded = CRhinoEventWatcher::alias_deleted},
    Row{.encoded = RasmRhinoAliasEventUndeleted, .decoded = CRhinoEventWatcher::alias_undeleted},
    Row{.encoded = RasmRhinoAliasEventModified, .decoded = CRhinoEventWatcher::alias_modified},
    Row{.encoded = RasmRhinoAliasEventSorted, .decoded = CRhinoEventWatcher::alias_sorted},
    Row{.encoded = RasmRhinoAliasEventCurrent, .decoded = CRhinoEventWatcher::alias_current},
};

constexpr auto rendering_infos = Correspondence{
    Row{.encoded = RasmRhinoRenderingInfoDithering, .decoded = CRhRdkEventWatcher::ri_dithering},
    Row{.encoded = RasmRhinoRenderingInfoCustomReflectiveEnvironment, .decoded = CRhRdkEventWatcher::ri_custom_reflective_env},
    Row{.encoded = RasmRhinoRenderingInfoRhinoSettings, .decoded = CRhRdkEventWatcher::ri_rhino_settings},
    Row{.encoded = RasmRhinoRenderingInfoRenderChannels, .decoded = CRhRdkEventWatcher::ri_render_channels},
    Row{.encoded = RasmRhinoRenderingInfoSafeFrame, .decoded = CRhRdkEventWatcher::ri_safe_frame},
    Row{.encoded = RasmRhinoRenderingInfoGroundPlane, .decoded = CRhRdkEventWatcher::ri_ground_plane},
    Row{.encoded = RasmRhinoRenderingInfoSkylight, .decoded = CRhRdkEventWatcher::ri_skylight},
    Row{.encoded = RasmRhinoRenderingInfoSun, .decoded = CRhRdkEventWatcher::ri_sun},
    Row{.encoded = RasmRhinoRenderingInfoBackgroundEnvironment, .decoded = CRhRdkEventWatcher::ri_background_env},
    Row{.encoded = RasmRhinoRenderingInfoCustomSkylightEnvironment, .decoded = CRhRdkEventWatcher::ri_custom_skylight_env},
    Row{.encoded = RasmRhinoRenderingInfoGammaLinearWorkflow, .decoded = CRhRdkEventWatcher::ri_gamma_linear_workflow},
    Row{.encoded = RasmRhinoRenderingInfoPostEffects, .decoded = CRhRdkEventWatcher::ri_post_effects},
};

constexpr auto render_mesh_changes = Correspondence{
    Row{.encoded = RasmRhinoRenderMeshChangeSingleObject, .decoded = CRhRdkEventWatcher::eCRMChanged::kSingleObject},
    Row{.encoded = RasmRhinoRenderMeshChangeWholeDocument, .decoded = CRhRdkEventWatcher::eCRMChanged::kWholeDocument},
    Row{.encoded = RasmRhinoRenderMeshChangeDocumentRenderMeshes, .decoded = CRhRdkEventWatcher::eCRMChanged::kDocumentRenderMeshes},
};

constexpr auto content_kinds = Correspondence{
    Row{.encoded = RasmRhinoContentKindUnset, .decoded = CRhRdkContent::Kinds::Unset},
    Row{.encoded = RasmRhinoContentKindMaterial, .decoded = CRhRdkContent::Kinds::Material},
    Row{.encoded = RasmRhinoContentKindEnvironment, .decoded = CRhRdkContent::Kinds::Environment},
    Row{.encoded = RasmRhinoContentKindTexture, .decoded = CRhRdkContent::Kinds::Texture},
};

constexpr auto registration_in = [](const Pool<Subscription>& subscriptions, RasmRhinoHandle handle) { return registration_of(subscriptions, handle, &Subscription::registration); };

constexpr auto objects = [](const CRhinoObject* const* list, int count) {
    return elements_of(list, std::in_range<std::size_t>(count) ? static_cast<std::size_t>(count) : 0U).value_or(std::span<const CRhinoObject* const>{});
};

}

// --- [MODELS] --------------------------------------------------------------------------

namespace {

struct Event {
    // --- [ENCODING]

    std::vector<std::uint32_t> numbers{};
    std::vector<RasmRhinoUuid> ids{};
    std::vector<std::uint16_t> text{};
    std::size_t split{};
    RasmRhinoUuid id{};
    std::uint32_t document{};
    std::uint32_t serial{};
    std::uint32_t value{};
    std::uint32_t previous{};
    std::int32_t index{};
    bool flag{};

    auto encode(std::span<std::int32_t> layers) const -> RasmRhinoEvent {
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

    static auto instances(const std::same_as<CRhRdkContentArray> auto&... contents) -> std::vector<RasmRhinoUuid> {
        std::vector<RasmRhinoUuid> ids;
        (ids.append_range(contents | std::views::transform([](const CRhRdkContent* content) { return std::bit_cast<RasmRhinoUuid>(content->InstanceId()); })), ...);
        return ids;
    }

    static auto collect(const CRhRdkUuidCollection& collection) -> std::vector<RasmRhinoUuid> {
        CRhRdkUuidCollection walked{collection};
        walked.ResetIterator();
        std::vector<RasmRhinoUuid> ids;
        for (UUID next{}; std::cmp_less(ids.size(), walked.Count()) && walked.Next(next);) {
            ids.push_back(std::bit_cast<RasmRhinoUuid>(next));
        }
        return ids;
    }

    // --- [CLASSIC]

    static auto of() -> Event { return {}; }

    static auto of(const CRhinoDoc& doc, bool quiet) -> Event { return {.document = doc.RuntimeSerialNumber(), .flag = quiet}; }

    static auto of(const CRhinoDoc& doc, const CRhinoObject& object, ON::mesh_type mesh_type) -> Event {
        return {.document = doc.RuntimeSerialNumber(), .serial = object.RuntimeSerialNumber(), .value = static_cast<std::uint32_t>(mesh_type)};
    }

    static auto of(RasmRhinoAliasEvent event, int alias_index) -> Event { return {.value = static_cast<std::uint32_t>(event), .index = alias_index}; }

    static auto of(RasmRhinoAliasEvent event, int alias_index, const CRhinoCommandAlias& old_settings) -> Event {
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
        const std::span selected = objects(parameters.m_object_selected_list, parameters.m_object_selected_count);
        const std::span deselected = objects(parameters.m_object_deselected_list, parameters.m_object_deselected_count);
        const std::span named = selected.empty() ? deselected : selected;
        const auto runtime_serial = [](const CRhinoObject* object) { return object->RuntimeSerialNumber(); };
        std::vector<std::uint32_t> numbers = selected | std::views::transform(runtime_serial) | std::ranges::to<std::vector>();
        numbers.append_range(deselected | std::views::transform(runtime_serial));
        return {.numbers = std::move(numbers), .split = selected.size(), .document = named.empty() ? 0U : named.front()->DocumentRuntimeSerialNumber()};
    }

    static auto of(const CRhinoDisplayModeSettingsChanged::CParameters& parameters) -> Event { return {.id = std::bit_cast<RasmRhinoUuid>(parameters.m_changed_display_mode_id)}; }

    static auto of(const CRhinoOnBeforePostReadViewUpdate::CParameters& parameters) -> Event {
        return {.document = parameters.m_fro == nullptr ? 0U : parameters.m_fro->DestinationDocumentSerialNumber(), .flag = parameters.m_fro != nullptr && parameters.m_fro->Merge()};
    }

    static auto of(const CRhinoModelessUserInterfaceDocChanged::CParameters& parameters) -> Event { return {.document = parameters.m_previous_modeless_ui_rhino_doc_sn}; }

    static auto of(const CRhinoTargetDocChanged::CParameters& parameters) -> Event { return {.document = parameters.m_previous_target_rhino_doc_sn}; }

    static auto of(const CRhinoUiFileEvent::CParameters& parameters) -> Event {
        return {.ids = {std::bit_cast<RasmRhinoUuid>(parameters.ItemId())}, .id = std::bit_cast<RasmRhinoUuid>(parameters.FileId())};
    }

    // --- [RENDERING]

    static auto of(bool busy) -> Event { return {.flag = busy}; }

    static auto of(RasmRhinoContentKind kind) -> Event { return {.value = static_cast<std::uint32_t>(kind)}; }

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

    static auto of(const CRhRdkDocument& rdk_document, RasmRhinoRenderMeshChange change, const CRhinoObject& object) -> Event {
        return {.document = rdk_document.RhinoDocSerial(), .serial = object.RuntimeSerialNumber(), .value = static_cast<std::uint32_t>(change)};
    }

    static auto of(const CRhRdkDocument& rdk_document, const ON_TextureMapping& mapping) -> Event {
        return {.id = std::bit_cast<RasmRhinoUuid>(mapping.Id()), .document = rdk_document.RhinoDocSerial()};
    }

    static auto of(const CRhRdkDocument& rdk_document, const CRhRdkUuidCollection& excluded) -> Event { return {.ids = collect(excluded), .document = rdk_document.RhinoDocSerial()}; }

    static auto of(const CRhRdkDocument& rdk_document, const CRhRdkContentArray& added, bool name_loaded) -> Event {
        return {.ids = instances(added), .document = rdk_document.RhinoDocSerial(), .flag = name_loaded};
    }

    static auto of(const CRhRdkDocument& rdk_document, const CRhRdkContent& content, CRhRdkEventWatcher::AutoDeletionStateChange change) -> Event {
        return {
            .id = std::bit_cast<RasmRhinoUuid>(content.InstanceId()),
            .document = rdk_document.RhinoDocSerial(),
            .flag = change == CRhRdkEventWatcher::AutoDeletionStateChange::Enter,
        };
    }

    static auto of(const CRhRdkContent& content) -> Event { return {.id = std::bit_cast<RasmRhinoUuid>(content.InstanceId()), .document = CRhinoDoc::RuntimeSerialNumber(content.DocumentAssoc())}; }

    static auto of(const CRhRdkContent& content, const UUID& group, const UUID& previous) -> Event {
        return {
            .ids = {std::bit_cast<RasmRhinoUuid>(group), std::bit_cast<RasmRhinoUuid>(previous)},
            .id = std::bit_cast<RasmRhinoUuid>(content.InstanceId()),
            .document = CRhinoDoc::RuntimeSerialNumber(content.DocumentAssoc()),
        };
    }

    static auto of(const CRhRdkContentArray& selected, const CRhRdkContentArray& editable, const UUID& editor) -> Event {
        return {.ids = instances(selected, editable), .split = std::ranges::size(selected), .id = std::bit_cast<RasmRhinoUuid>(editor)};
    }

    static auto of(const CRhRdkContentFactory& factory) -> Event {
        return {.id = std::bit_cast<RasmRhinoUuid>(factory.ContentTypeId()), .value = static_cast<std::uint32_t>(content_kinds.encode(factory.Kind()).value_or(RasmRhinoContentKindUnset))};
    }

    static auto of(const IRhRdkRenderSession& session, bool success) -> Event {
        return {.id = std::bit_cast<RasmRhinoUuid>(session.RenderSessionId()), .document = session.RhinoDocSerialNumber(), .flag = success};
    }
};

struct Source {
    RasmRhinoEventKind kind;
    Start start;
};

}

// --- [SERVICES] ------------------------------------------------------------------------

class Watcher {
public:
    explicit Watcher(RasmRhinoEventKind kind)
        : kind_{kind} {}

    Watcher(const Watcher&) = delete("Rhino calls each watcher at its registered address for the life of the process");
    Watcher(Watcher&&) = delete("Rhino calls each watcher at its registered address for the life of the process");
    auto operator=(const Watcher&) -> Watcher& = delete("Rhino calls each watcher at its registered address for the life of the process");
    auto operator=(Watcher&&) -> Watcher& = delete("Rhino calls each watcher at its registered address for the life of the process");

    virtual ~Watcher() = default;

    // --- [CLAIMS]

    auto kind() const -> RasmRhinoEventKind { return kind_; }

    auto attach(std::weak_ptr<Pool<Subscription>> subscriptions, RasmRhinoHandle handle, const ON_UUID& subject) -> std::expected<void, Refusal> {
        return enable(subject).transform([this, &subscriptions, handle] {
            subscriptions_ = std::move(subscriptions);
            handle_ = handle;
            epoch_.fetch_add(1U, std::memory_order_relaxed);
        });
    }

    auto detach() -> void {
        epoch_.fetch_add(1U, std::memory_order_relaxed);
        subscriptions_.reset();
        disable();
    }

private:
    virtual auto enable(const ON_UUID& subject) -> std::expected<void, Refusal> = 0;

    virtual auto disable() -> void = 0;

    RasmRhinoEventKind kind_;
    std::atomic<std::uint64_t> epoch_{0U};
    std::weak_ptr<Pool<Subscription>> subscriptions_;
    RasmRhinoHandle handle_{};

    // --- [DELIVERY]

protected:
    auto attached() const -> bool { return epoch_.load(std::memory_order_relaxed) % 2U == 1U; }

    template <typename... Arguments>
    auto deliver(RasmRhinoEventKind kind, const Arguments&... arguments) const -> void {
        const std::uint64_t current = epoch_.load(std::memory_order_relaxed);
        if (kind != kind_ || current % 2U == 0U) {
            return;
        }
        if (::RhinoIsMainThread()) {
            announce(Event::of(arguments...));
            return;
        }
        post(current, std::make_shared<const Event>(Event::of(arguments...)));
    }

    template <typename... Arguments>
    auto deliver_before(RasmRhinoEventKind kind, const Arguments&... arguments) const -> void {
        if (::RhinoIsMainThread()) {
            deliver(kind, arguments...);
        }
    }

    template <typename... Arguments>
    auto answer(std::span<std::int32_t> layers, const Arguments&... arguments) const -> RasmRhinoStatus {
        return ask(subscriptions_, registration_in, handle_, Event::of(arguments...).encode(layers));
    }

private:
    auto announce(const Event& event) const -> void { tell(subscriptions_, registration_in, handle_, event.encode({})); }

    auto post(std::uint64_t posted, const std::shared_ptr<const Event>& event) const -> void {
        auto* const main = CFRunLoopGetMain();
        CFRunLoopPerformBlock(main, kCFRunLoopCommonModes, ^{
            if (epoch_.load(std::memory_order_relaxed) == posted) {
                announce(*event);
            }
        });
        CFRunLoopWakeUp(main);
    }
};

namespace {

template <typename Sdk>
class SdkWatcher : public Sdk, public Watcher {
public:
    template <typename... Arguments>
    explicit SdkWatcher(RasmRhinoEventKind kind, const Arguments&... arguments)
        : Sdk(arguments...), Watcher{kind} {}

private:
    auto enable(const ON_UUID& subject) -> std::expected<void, Refusal> override {
        return require(ON_UuidIsNil(subject), Refusal::Invalid).and_then([this] {
            this->Enable(true);
            return require(this->IsEnabled(), Refusal::Declined);
        });
    }

    auto disable() -> void override { this->Enable(false); }
};

class EventWatcher final : public SdkWatcher<CRhinoEventWatcher> {
public:
    using SdkWatcher::SdkWatcher;

    // --- [EVENTS]

    void OnUpdateObjectMesh(CRhinoDoc& doc, CRhinoObject& object, ON::mesh_type mesh_type) override { deliver(RasmRhinoEventKindUpdateObjectMesh, doc, object, mesh_type); }

    auto DeleteLayerCheck(CRhinoDoc& doc, ON_SimpleArray<int>& layer_index_list, bool quiet) -> int override {
        if (kind() != RasmRhinoEventKindDeleteLayerCheck || !attached()) {
            return CRhinoEventWatcher::DeleteLayerCheck(doc, layer_index_list, quiet);
        }
        if (!::RhinoIsMainThread()) {
            return 0;
        }
        std::vector<std::int32_t> staged = layer_index_list | std::ranges::to<std::vector>();
        const RasmRhinoStatus status = answer(staged, doc, quiet);
        if (status == RasmRhinoStatusMissing) {
            return CRhinoEventWatcher::DeleteLayerCheck(doc, layer_index_list, quiet);
        }
        if (status != RasmRhinoStatusDone || std::ranges::all_of(staged, [](std::int32_t layer) { return layer < 0; })) {
            return 0;
        }
        if (std::ranges::equal(staged, layer_index_list)) {
            return 1;
        }
        std::ranges::copy(staged, layer_index_list.begin());
        return 2;
    }

    void AliasTableEvent(alias_event event, const CRhinoAppAliasList&, int alias_index, const CRhinoCommandAlias* old_settings) override {
        const std::optional<RasmRhinoAliasEvent> encoded = alias_events.encode(event);
        if (encoded && old_settings != nullptr) {
            deliver(RasmRhinoEventKindAliasTable, *encoded, alias_index, *old_settings);
        } else if (encoded) {
            deliver(RasmRhinoEventKindAliasTable, *encoded, alias_index);
        }
    }

    void OnObjectReplaced(unsigned int rhino_doc_serial_number, unsigned int deleted_object_sn, unsigned int added_object_sn) override {
        deliver(RasmRhinoEventKindObjectReplaced, rhino_doc_serial_number, deleted_object_sn, added_object_sn);
    }
};

class RdkEventWatcher final : public SdkWatcher<CRhRdkEventWatcher> {
public:
    RdkEventWatcher(RasmRhinoEventKind kind, std::optional<ON_UUID> custom)
        : SdkWatcher{kind, false}, custom_{custom} {}

    // --- [DOCUMENTS]

    void OnLazyTimer() override { deliver(RasmRhinoEventKindLazyTimer); }

    void OnRenderingSettingsChanged(const CRhRdkDocument& rdk_document, rendering_info info, const void*) override {
        if (const std::optional<RasmRhinoRenderingInfo> encoded = rendering_infos.encode(info)) {
            deliver(RasmRhinoEventKindRenderingSettingsChanged, rdk_document, *encoded);
        }
    }

    void OnPostEffectSettingsChanged(const CRhRdkDocument& rdk_document, const void*) override { deliver(RasmRhinoEventKindPostEffectSettingsChanged, rdk_document); }

    void OnRhinoSettingsChanged(const CRhRdkDocument& rdk_document) override { deliver(RasmRhinoEventKindRhinoSettingsChanged, rdk_document); }

    void OnDisplayUpdateBegin() override { deliver(RasmRhinoEventKindDisplayUpdateBegin); }

    void OnDisplayUpdateEnded() override { deliver(RasmRhinoEventKindDisplayUpdateEnded); }

    // --- [CONTENTS]

    void OnContentRenaming(const CRhRdkContent& content) override { deliver_before(RasmRhinoEventKindContentRenaming, content); }

    void OnContentNotesChanging(const CRhRdkContent& content) override { deliver_before(RasmRhinoEventKindContentNotesChanging, content); }

    void OnContentNotesChanged(const CRhRdkContent& content) override { deliver(RasmRhinoEventKindContentNotesChanged, content); }

    void OnContentTagsChanging(const CRhRdkContent& content) override { deliver_before(RasmRhinoEventKindContentTagsChanging, content); }

    void OnContentTagsChanged(const CRhRdkContent& content) override { deliver(RasmRhinoEventKindContentTagsChanged, content); }

    void OnContentSelection(const CRhRdkContentArray& selected, const CRhRdkContentArray& editable, const UUID& editor) override {
        deliver(RasmRhinoEventKindContentSelection, selected, editable, editor);
    }

    void OnContentAutoDeletion(const CRhRdkDocument& rdk_document, const CRhRdkContent& content, AutoDeletionStateChange change) override {
        deliver(RasmRhinoEventKindContentAutoDeletion, rdk_document, content, change);
    }

    void OnContentAddedByUser(const CRhRdkDocument& rdk_document, const CRhRdkContentArray& added, bool name_loaded) override {
        deliver(RasmRhinoEventKindContentAddedByUser, rdk_document, added, name_loaded);
    }

    void OnContentFilterChanged(const CRhRdkDocument& rdk_document, const CRhRdkUuidCollection& excluded) override { deliver(RasmRhinoEventKindContentFilterChanged, rdk_document, excluded); }

    void OnContentBlossomBegin(const CRhRdkBasicMaterial& material) override { deliver_before(RasmRhinoEventKindContentBlossomBegin, material); }

    void OnContentBlossomEnd(const CRhRdkBasicMaterial* blossom) override {
        if (blossom != nullptr) {
            deliver(RasmRhinoEventKindContentBlossomEnd, *blossom);
        } else {
            deliver(RasmRhinoEventKindContentBlossomEnd);
        }
    }

    void OnContentGroupIdChanged(const CRhRdkContent& content, const UUID& group, const UUID& previous) override { deliver(RasmRhinoEventKindContentGroupIdChanged, content, group, previous); }

    // --- [FACTORIES]

    void OnFactoryAdded(const CRhRdkContentFactory& factory) override { deliver(RasmRhinoEventKindFactoryAdded, factory); }

    void OnAllFactoriesAdded() override { deliver(RasmRhinoEventKindAllFactoriesAdded); }

    void OnFactoryDeleting(const CRhRdkContentFactory& factory) override { deliver_before(RasmRhinoEventKindFactoryDeleting, factory); }

    void OnFactoryDeleted(CRhRdkContent::Kinds deleted) override {
        if (const std::optional<RasmRhinoContentKind> encoded = content_kinds.encode(deleted)) {
            deliver(RasmRhinoEventKindFactoryDeleted, *encoded);
        }
    }

    // --- [RENDERING]

    void OnRenderingFinished(const IRhRdkRenderSession& session, bool success) override { deliver(RasmRhinoEventKindRenderingFinished, session, success); }

    void OnRenderEngineStateChanged(bool busy) override { deliver(RasmRhinoEventKindRenderEngineStateChanged, busy); }

    void OnCustomEvent(const UUID& code, void*) override {
        if (custom_ == code) {
            deliver(kind());
        }
    }

    // --- [OBJECTS]

    void TextureMappingTableEvent(const CRhRdkDocument& rdk_document, const ON_TextureMapping& mapping) override { deliver(RasmRhinoEventKindTextureMappingTable, rdk_document, mapping); }

    void OnModifyObjectTextureMapping(const CRhRdkDocument&, const CRhinoObject& obj) override { deliver(RasmRhinoEventKindModifyObjectTextureMapping, obj); }

    void OnCustomRenderMeshesChanged(const CRhRdkDocument& rdk_document, const CRhinoObject* object, eCRMChanged crmc) override {
        const std::optional<RasmRhinoRenderMeshChange> encoded = render_mesh_changes.encode(crmc);
        if (encoded && object != nullptr) {
            deliver(RasmRhinoEventKindCustomRenderMeshesChanged, rdk_document, *encoded, *object);
        } else if (encoded) {
            deliver(RasmRhinoEventKindCustomRenderMeshesChanged, rdk_document, *encoded);
        }
    }

    void OnDecalAdded(const CRhinoObject& obj, const IRhRdkDecal& decal) override { deliver(RasmRhinoEventKindDecalChanged, obj, decal); }

    void OnDecalDeleted(const CRhinoObject& obj, RDK_DECAL_CRC old_decal_crc) override { deliver(RasmRhinoEventKindDecalChanged, obj, old_decal_crc); }

    void OnDecalModified(const CRhinoObject& obj, const IRhRdkDecal& decal, RDK_DECAL_CRC old_decal_crc) override { deliver(RasmRhinoEventKindDecalChanged, obj, decal, old_decal_crc); }

private:
    std::optional<ON_UUID> custom_;
};

template <typename Notification>
class NotificationWatcher final : public SdkWatcher<Notification> {
public:
    using SdkWatcher<Notification>::SdkWatcher;

    void Notify(const Notification::CParameters& parameters) override { this->deliver(this->kind(), parameters); }
};

template <>
void NotificationWatcher<CRhinoOnBeforePostReadViewUpdate>::Notify(const CParameters& parameters) {
    deliver_before(kind(), parameters);
}

template <>
void NotificationWatcher<CRhinoUiFileEvent>::Notify(const CParameters& parameters) {
    if (parameters.EventId() == EventId()) {
        deliver(kind(), parameters);
    }
}

class RenderWindowWatcher final : public IRhRdkRenderWindow::IEventWatcher, public Watcher {
public:
    RenderWindowWatcher(RasmRhinoEventKind kind, Hints hint)
        : Watcher{kind}, hint_{hint} {}

    // --- [EVENTS]

    void OnRenderWindowEvent(Hints hint) override {
        if (hint == hint_) {
            deliver(kind());
        }
    }

    auto EVF(const wchar_t*, void*) -> void* override { return nullptr; }

private:
    auto enable(const ON_UUID& subject) -> std::expected<void, Refusal> override {
        return present(::RhRdkFindRenderWindow(subject), Refusal::Missing).transform([this, &subject](IRhRdkRenderWindow& window) {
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
    ON_UUID session_ = ON_nil_uuid;
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [STARTS]

template <std::derived_from<Watcher> Made>
auto adopt(std::unique_ptr<Made> made) -> std::reference_wrapper<Watcher> {
    return *made.release();
}

auto start_event_watcher(const Watch& watch) -> std::expected<std::reference_wrapper<Watcher>, Refusal> {
    auto made = std::make_unique<EventWatcher>(watch.kind, has_flag(watch.headless, RasmRhinoHeadlessFlagBitsDocuments), has_flag(watch.headless, RasmRhinoHeadlessFlagBitsApplication));
    made->Register();
    return adopt(std::move(made));
}

template <typename Notification, const ON_UUID*... Identity>
auto start_notification_watcher(const Watch& watch) -> std::expected<std::reference_wrapper<Watcher>, Refusal> {
    const auto product = std::bit_cast<ON_UUID>(watch.product);
    std::unique_ptr<NotificationWatcher<Notification>> made = [&watch, &product] {
        if constexpr (sizeof...(Identity) != 0U) {
            return std::make_unique<NotificationWatcher<Notification>>(watch.kind, product, *Identity...);
        } else if constexpr (HeadlessAware<Notification>) {
            return std::make_unique<NotificationWatcher<Notification>>(
                watch.kind, product, has_flag(watch.headless, RasmRhinoHeadlessFlagBitsDocuments), has_flag(watch.headless, RasmRhinoHeadlessFlagBitsApplication));
        } else {
            return std::make_unique<NotificationWatcher<Notification>>(watch.kind, product);
        }
    }();
    return require(made->Register(), Refusal::Declined).transform([&made] { return adopt(std::move(made)); });
}

template <const ON_UUID*... Custom>
auto start_rdk_event_watcher(const Watch& watch) -> std::expected<std::reference_wrapper<Watcher>, Refusal> {
    return adopt(std::make_unique<RdkEventWatcher>(watch.kind, std::optional<ON_UUID>{*Custom...}));
}

template <IRhRdkRenderWindow::IEventWatcher::Hints Hint>
auto start_render_window_watcher(const Watch& watch) -> std::expected<std::reference_wrapper<Watcher>, Refusal> {
    return adopt(std::make_unique<RenderWindowWatcher>(watch.kind, Hint));
}

// --- [SOURCES]

constexpr auto sources = std::to_array<Source>({
    {.kind = RasmRhinoEventKindUpdateObjectMesh, .start = start_event_watcher},
    {.kind = RasmRhinoEventKindDeleteLayerCheck, .start = start_event_watcher},
    {.kind = RasmRhinoEventKindAliasTable, .start = start_event_watcher},
    {.kind = RasmRhinoEventKindObjectReplaced, .start = start_event_watcher},
    {.kind = RasmRhinoEventKindChangeObjectSelectState, .start = start_notification_watcher<CRhinoOnChangeObjectSelectState>},
    {.kind = RasmRhinoEventKindDisplayModeSettingsChanged, .start = start_notification_watcher<CRhinoDisplayModeSettingsChanged>},
    {.kind = RasmRhinoEventKindBeforePostReadViewUpdate, .start = start_notification_watcher<CRhinoOnBeforePostReadViewUpdate>},
    {.kind = RasmRhinoEventKindModelessUserInterfaceDocChanged, .start = start_notification_watcher<CRhinoModelessUserInterfaceDocChanged>},
    {.kind = RasmRhinoEventKindTargetDocChanged, .start = start_notification_watcher<CRhinoTargetDocChanged>},
    {.kind = RasmRhinoEventKindUiFileOpen, .start = start_notification_watcher<CRhinoUiFileEvent, &file_open_event>},
    {.kind = RasmRhinoEventKindUiFileClosed, .start = start_notification_watcher<CRhinoUiFileEvent, &file_closed_event>},
    {.kind = RasmRhinoEventKindUiFileMacroNew, .start = start_notification_watcher<CRhinoUiFileEvent, &file_macro_new_event>},
    {.kind = RasmRhinoEventKindUiFileMacroDelete, .start = start_notification_watcher<CRhinoUiFileEvent, &file_macro_delete_event>},
    {.kind = RasmRhinoEventKindUiFileMacroModified, .start = start_notification_watcher<CRhinoUiFileEvent, &file_macro_modified_event>},
    {.kind = RasmRhinoEventKindLazyTimer, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindRenderingSettingsChanged, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindPostEffectSettingsChanged, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindDisplayUpdateBegin, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindDisplayUpdateEnded, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindUserDataTransformed, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindContentRenaming, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindContentNotesChanging, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindContentNotesChanged, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindContentTagsChanging, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindContentTagsChanged, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindContentSelection, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindContentAutoDeletion, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindContentAddedByUser, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindContentFilterChanged, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindContentBlossomBegin, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindContentBlossomEnd, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindContentGroupIdChanged, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindFactoryAdded, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindAllFactoriesAdded, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindFactoryDeleting, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindFactoryDeleted, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindRhinoSettingsChanged, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindRenderingFinished, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindRenderEngineStateChanged, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindTextureMappingTable, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindModifyObjectTextureMapping, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindCustomRenderMeshesChanged, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindDecalChanged, .start = start_rdk_event_watcher<>},
    {.kind = RasmRhinoEventKindAsynchronousBakingCompleted, .start = start_rdk_event_watcher<&uuidEventAsynchronousBakingCompleted>},
    {.kind = RasmRhinoEventKindPostEffectParamChanged, .start = start_rdk_event_watcher<&uuidEventPostEffectParamChanged>},
    {.kind = RasmRhinoEventKindRenderWindowChannel, .start = start_render_window_watcher<IRhRdkRenderWindow::IEventWatcher::Hints::Channel>},
    {.kind = RasmRhinoEventKindRenderWindowSessionState, .start = start_render_window_watcher<IRhRdkRenderWindow::IEventWatcher::Hints::SessionState>},
    {.kind = RasmRhinoEventKindRenderWindowPostEffectProgress, .start = start_render_window_watcher<IRhRdkRenderWindow::IEventWatcher::Hints::PostEffectProgress>},
    {.kind = RasmRhinoEventKindRenderWindowHistogram, .start = start_render_window_watcher<IRhRdkRenderWindow::IEventWatcher::Hints::Histogram>},
    {.kind = RasmRhinoEventKindRenderWindowPostEffectOnOff, .start = start_render_window_watcher<IRhRdkRenderWindow::IEventWatcher::Hints::PostEffectOnOff>},
});

static_assert(std::ranges::equal(
                  sources, std::views::indices(sources.size()), [](RasmRhinoEventKind kind, std::size_t index) { return std::cmp_equal(std::to_underlying(kind), index); }, &Source::kind)
              && sources.back().kind == RasmRhinoEventKindRenderWindowPostEffectOnOff);

// --- [IDLE]

auto take(IdleWatchers& idle, const Watch& watch) -> std::expected<std::reference_wrapper<Watcher>, Refusal> {
    const auto found = idle.find(watch);
    if (found != idle.end()) {
        const std::reference_wrapper<Watcher> watcher = found->second;
        idle.erase(found);
        return watcher;
    }
    const auto source = std::ranges::find(sources, watch.kind, &Source::kind);
    return source == sources.end() ? std::unexpected{Refusal::Invalid} : source->start(watch);
}

}

// --- [STATE]

State::State(const ON_UUID& product, std::uint32_t serial)
    : product_{std::bit_cast<std::array<std::uint8_t, sizeof(ON_UUID)>>(product)}, subscriptions_{std::make_shared<Pool<Subscription>>(serial)} {
    if (idle == nullptr) {
        idle = std::make_unique<IdleWatchers>().release();
    }
}

State::~State() {
    for (const auto entry : subscriptions_->entries()) {
        Watcher& watcher = entry.value.get().watcher;
        watcher.detach();
        idle->emplace(entry.value.get().watch, watcher);
    }
}

auto State::watch(RasmRhinoEventKind kind, RasmRhinoHeadlessFlags headless, const ON_UUID& subject, RasmRhinoEventWatcherCallbacks callbacks) -> std::expected<RasmRhinoHandle, Refusal> {
    return flag_set_of<RasmRhinoHeadlessFlagBitsDocuments, RasmRhinoHeadlessFlagBitsApplication>(headless).and_then([this, kind, &subject, callbacks](RasmRhinoHeadlessFlags flags) {
        const Watch watch{.product = product_, .kind = kind, .headless = flags};
        return take(*idle, watch).and_then([this, &watch, &subject, callbacks](Watcher& watcher) { return subscribe(watch, watcher, subject, callbacks); });
    });
}

auto State::release(RasmRhinoHandle handle) -> std::expected<void, Refusal> {
    return subscriptions_->find(handle).and_then([this, handle](Subscription& held) {
        const Watch watch = held.watch;
        Watcher& watcher = held.watcher;
        watcher.detach();
        return subscriptions_->remove(handle).transform([&watch, &watcher] { idle->emplace(watch, watcher); });
    });
}

auto State::subscribe(const Watch& watch, Watcher& watcher, const ON_UUID& subject, RasmRhinoEventWatcherCallbacks callbacks) -> std::expected<RasmRhinoHandle, Refusal> {
    const std::expected<RasmRhinoHandle, Refusal> added = subscriptions_->add([this, &watch, &watcher, &subject, callbacks](RasmRhinoHandle handle) {
        return watcher.attach(subscriptions_, handle, subject).transform([&watch, &watcher, callbacks] {
            return Subscription{.registration = Registration{callbacks}, .watch = watch, .watcher = watcher};
        });
    });
    if (!added) {
        idle->emplace(watch, watcher);
    }
    return added;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_events_watcher_register(RasmRhinoSession* _Nonnull session,
                                                              RasmRhinoEventKind kind,
                                                              RasmRhinoHeadlessFlags headless,
                                                              RasmRhinoUuid subject,
                                                              RasmRhinoEventWatcherCallbacks callbacks,
                                                              RasmRhinoHandle* _Nonnull handle) noexcept {
    return status_of(session->events->watch(kind, headless, std::bit_cast<ON_UUID>(subject), callbacks), *handle);
}

}
