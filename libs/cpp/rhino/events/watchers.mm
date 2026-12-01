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
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::events {

// --- [TYPES] ---------------------------------------------------------------------------

using Start = auto (*)(const Watch& watch) -> std::expected<std::reference_wrapper<Watcher>, Refusal>;

namespace {

template <typename Unit, typename Code>
using Conversion = auto(int, const Unit*, int, Code*, int, unsigned int*, unsigned int, ON__UINT32, const Unit**) -> int;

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
    Row{.face = RasmRhinoAliasEventAdded, .sdk = CRhinoEventWatcher::alias_added},
    Row{.face = RasmRhinoAliasEventDeleted, .sdk = CRhinoEventWatcher::alias_deleted},
    Row{.face = RasmRhinoAliasEventUndeleted, .sdk = CRhinoEventWatcher::alias_undeleted},
    Row{.face = RasmRhinoAliasEventModified, .sdk = CRhinoEventWatcher::alias_modified},
    Row{.face = RasmRhinoAliasEventSorted, .sdk = CRhinoEventWatcher::alias_sorted},
    Row{.face = RasmRhinoAliasEventCurrent, .sdk = CRhinoEventWatcher::alias_current},
};

constexpr auto rendering_infos = Correspondence{
    Row{.face = RasmRhinoRenderingInfoDithering, .sdk = CRhRdkEventWatcher::ri_dithering},
    Row{.face = RasmRhinoRenderingInfoCustomReflectiveEnvironment, .sdk = CRhRdkEventWatcher::ri_custom_reflective_env},
    Row{.face = RasmRhinoRenderingInfoRhinoSettings, .sdk = CRhRdkEventWatcher::ri_rhino_settings},
    Row{.face = RasmRhinoRenderingInfoRenderChannels, .sdk = CRhRdkEventWatcher::ri_render_channels},
    Row{.face = RasmRhinoRenderingInfoSafeFrame, .sdk = CRhRdkEventWatcher::ri_safe_frame},
    Row{.face = RasmRhinoRenderingInfoGroundPlane, .sdk = CRhRdkEventWatcher::ri_ground_plane},
    Row{.face = RasmRhinoRenderingInfoSkylight, .sdk = CRhRdkEventWatcher::ri_skylight},
    Row{.face = RasmRhinoRenderingInfoSun, .sdk = CRhRdkEventWatcher::ri_sun},
    Row{.face = RasmRhinoRenderingInfoBackgroundEnvironment, .sdk = CRhRdkEventWatcher::ri_background_env},
    Row{.face = RasmRhinoRenderingInfoCustomSkylightEnvironment, .sdk = CRhRdkEventWatcher::ri_custom_skylight_env},
    Row{.face = RasmRhinoRenderingInfoGammaLinearWorkflow, .sdk = CRhRdkEventWatcher::ri_gamma_linear_workflow},
    Row{.face = RasmRhinoRenderingInfoPostEffects, .sdk = CRhRdkEventWatcher::ri_post_effects},
};

constexpr auto render_mesh_changes = Correspondence{
    Row{.face = RasmRhinoRenderMeshChangeSingleObject, .sdk = CRhRdkEventWatcher::eCRMChanged::kSingleObject},
    Row{.face = RasmRhinoRenderMeshChangeWholeDocument, .sdk = CRhRdkEventWatcher::eCRMChanged::kWholeDocument},
    Row{.face = RasmRhinoRenderMeshChangeDocumentRenderMeshes, .sdk = CRhRdkEventWatcher::eCRMChanged::kDocumentRenderMeshes},
};

constexpr auto content_kinds = Correspondence{
    Row{.face = RasmRhinoContentKindUnset, .sdk = CRhRdkContent::Kinds::Unset},
    Row{.face = RasmRhinoContentKindMaterial, .sdk = CRhRdkContent::Kinds::Material},
    Row{.face = RasmRhinoContentKindEnvironment, .sdk = CRhRdkContent::Kinds::Environment},
    Row{.face = RasmRhinoContentKindTexture, .sdk = CRhRdkContent::Kinds::Texture},
};

constexpr auto registration_in = [](const Pool<Subscription>& subscriptions, RasmRhinoHandle handle) { return registration_of(subscriptions, handle, &Subscription::registration); };

constexpr auto objects = [](const CRhinoObject* const* list, int count) {
    return elements_of(list, std::in_range<std::size_t>(count) ? static_cast<std::size_t>(count) : 0U).value_or(std::span<const CRhinoObject* const>{});
};

}

// --- [MODELS] --------------------------------------------------------------------------

namespace {

struct Event {
    // --- [FACE]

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

    auto lent(std::span<std::int32_t> layers) const -> RasmRhinoEvent {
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

    template <typename Unit, typename Code>
    static auto transcoded(Conversion<Unit, Code>& convert, std::type_identity_t<std::span<const Unit>> units) -> std::vector<Code> {
        const auto into = [&convert, units](std::span<Code> codes) {
            const ON_UnicodeErrorParameters& masked = ON_UnicodeErrorParameters::MaskErrors;
            return static_cast<std::size_t>(
                std::max(convert(0, units.data(), static_cast<int>(units.size()), codes.data(), static_cast<int>(codes.size()), nullptr, masked.m_error_mask, masked.m_error_code_point, nullptr), 0));
        };
        std::vector<Code> codes(into({}));
        codes.resize(into(codes));
        return codes;
    }

    static auto utf16(const ON_wString& text) -> std::vector<std::uint16_t> {
        return transcoded(ON_ConvertUTF32ToUTF16, transcoded(ON_ConvertWideCharToUTF32, std::wstring_view{text.Array(), static_cast<std::size_t>(text.Length())}));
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
            .text = std::array{utf16(old_settings.m_alias), utf16(old_settings.m_macro)} | std::views::join_with(std::uint16_t{0}) | std::ranges::to<std::vector>(),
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

    template <typename Face>
        requires std::is_enum_v<Face>
    static auto of(const CRhRdkDocument& rdk_document, Face face) -> Event {
        return {.document = rdk_document.RhinoDocSerial(), .value = static_cast<std::uint32_t>(face)};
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

    Watcher(const Watcher&) = delete("Rhino calls a watcher at the address it registered, for the life of the process");
    Watcher(Watcher&&) = delete("Rhino calls a watcher at the address it registered, for the life of the process");
    auto operator=(const Watcher&) -> Watcher& = delete("Rhino calls a watcher at the address it registered, for the life of the process");
    auto operator=(Watcher&&) -> Watcher& = delete("Rhino calls a watcher at the address it registered, for the life of the process");

    virtual ~Watcher() = default;

    // --- [CLAIMS]

    auto kind() const -> RasmRhinoEventKind { return kind_; }

    auto claim(std::weak_ptr<Pool<Subscription>> subscriptions, RasmRhinoHandle handle, const ON_UUID& subject) -> std::expected<void, Refusal> {
        return listen(subject).transform([this, &subscriptions, handle] {
            subscriptions_ = std::move(subscriptions);
            handle_ = handle;
            claims_.fetch_add(1U, std::memory_order_relaxed);
        });
    }

    auto vacate() -> void {
        claims_.fetch_add(1U, std::memory_order_relaxed);
        subscriptions_.reset();
        quiet();
    }

private:
    virtual auto listen(const ON_UUID& subject) -> std::expected<void, Refusal> = 0;

    virtual auto quiet() -> void = 0;

    RasmRhinoEventKind kind_;
    std::atomic<std::uint64_t> claims_{0U};
    std::weak_ptr<Pool<Subscription>> subscriptions_;
    RasmRhinoHandle handle_{};

    // --- [DELIVERY]

protected:
    auto claimed() const -> bool { return claims_.load(std::memory_order_relaxed) % 2U == 1U; }

    template <typename... Arguments>
    auto deliver(RasmRhinoEventKind kind, const Arguments&... arguments) const -> void {
        const std::uint64_t current = claims_.load(std::memory_order_relaxed);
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
        return ask(subscriptions_, registration_in, handle_, Event::of(arguments...).lent(layers));
    }

private:
    auto announce(const Event& event) const -> void { tell(subscriptions_, registration_in, handle_, event.lent({})); }

    auto post(std::uint64_t posted, const std::shared_ptr<const Event>& event) const -> void {
        auto* const main = CFRunLoopGetMain();
        CFRunLoopPerformBlock(main, kCFRunLoopCommonModes, ^{
            if (claims_.load(std::memory_order_relaxed) == posted) {
                announce(*event);
            }
        });
        CFRunLoopWakeUp(main);
    }
};

namespace {

template <typename Sdk>
class Enabled : public Sdk, public Watcher {
public:
    template <typename... Arguments>
    explicit Enabled(RasmRhinoEventKind kind, const Arguments&... arguments)
        : Sdk(arguments...), Watcher{kind} {}

private:
    auto listen(const ON_UUID& subject) -> std::expected<void, Refusal> override {
        return require(ON_UuidIsNil(subject), Refusal::Invalid).and_then([this] {
            this->Enable(true);
            return require(this->IsEnabled(), Refusal::Declined);
        });
    }

    auto quiet() -> void override { this->Enable(false); }
};

class Classic final : public Enabled<CRhinoEventWatcher> {
public:
    using Enabled::Enabled;

    // --- [EVENTS]

    void OnUpdateObjectMesh(CRhinoDoc& doc, CRhinoObject& object, ON::mesh_type mesh_type) override { deliver(RasmRhinoEventKindUpdateObjectMesh, doc, object, mesh_type); }

    auto DeleteLayerCheck(CRhinoDoc& doc, ON_SimpleArray<int>& layer_index_list, bool quiet) -> int override {
        if (kind() != RasmRhinoEventKindDeleteLayerCheck || !claimed()) {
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

class Rendering final : public Enabled<CRhRdkEventWatcher> {
public:
    Rendering(RasmRhinoEventKind kind, std::optional<ON_UUID> custom)
        : Enabled{kind, false}, custom_{custom} {}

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
class Notified final : public Enabled<Notification> {
public:
    using Enabled<Notification>::Enabled;

    void Notify(const Notification::CParameters& parameters) override { this->deliver(this->kind(), parameters); }
};

template <>
void Notified<CRhinoOnBeforePostReadViewUpdate>::Notify(const CParameters& parameters) {
    deliver_before(kind(), parameters);
}

template <>
void Notified<CRhinoUiFileEvent>::Notify(const CParameters& parameters) {
    if (parameters.EventId() == EventId()) {
        deliver(kind(), parameters);
    }
}

class Window final : public IRhRdkRenderWindow::IEventWatcher, public Watcher {
public:
    Window(RasmRhinoEventKind kind, Hints hint)
        : Watcher{kind}, hint_{hint} {}

    // --- [EVENTS]

    void OnRenderWindowEvent(Hints hint) override {
        if (hint == hint_) {
            deliver(kind());
        }
    }

    auto EVF(const wchar_t*, void*) -> void* override { return nullptr; }

private:
    auto listen(const ON_UUID& subject) -> std::expected<void, Refusal> override {
        return present(::RhRdkFindRenderWindow(subject), Refusal::Missing).transform([this, &subject](IRhRdkRenderWindow& window) {
            window.RegisterEventWatcher(*this);
            session_ = subject;
        });
    }

    auto quiet() -> void override {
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

auto start_classic(const Watch& watch) -> std::expected<std::reference_wrapper<Watcher>, Refusal> {
    auto made = std::make_unique<Classic>(watch.kind, has_flag(watch.headless, RasmRhinoHeadlessFlagBitsDocuments), has_flag(watch.headless, RasmRhinoHeadlessFlagBitsApplication));
    made->Register();
    return adopt(std::move(made));
}

template <typename Notification, const ON_UUID*... Identity>
auto start_notified(const Watch& watch) -> std::expected<std::reference_wrapper<Watcher>, Refusal> {
    const auto product = std::bit_cast<ON_UUID>(watch.product);
    std::unique_ptr<Notified<Notification>> made = [&watch, &product] {
        if constexpr (sizeof...(Identity) != 0U) {
            return std::make_unique<Notified<Notification>>(watch.kind, product, *Identity...);
        } else if constexpr (HeadlessAware<Notification>) {
            return std::make_unique<Notified<Notification>>(
                watch.kind, product, has_flag(watch.headless, RasmRhinoHeadlessFlagBitsDocuments), has_flag(watch.headless, RasmRhinoHeadlessFlagBitsApplication));
        } else {
            return std::make_unique<Notified<Notification>>(watch.kind, product);
        }
    }();
    return require(made->Register(), Refusal::Declined).transform([&made] { return adopt(std::move(made)); });
}

template <const ON_UUID*... Custom>
auto start_rendering(const Watch& watch) -> std::expected<std::reference_wrapper<Watcher>, Refusal> {
    return adopt(std::make_unique<Rendering>(watch.kind, std::optional<ON_UUID>{*Custom...}));
}

template <IRhRdkRenderWindow::IEventWatcher::Hints Hint>
auto start_window(const Watch& watch) -> std::expected<std::reference_wrapper<Watcher>, Refusal> {
    return adopt(std::make_unique<Window>(watch.kind, Hint));
}

// --- [SOURCES]

constexpr auto sources = std::to_array<Source>({
    {.kind = RasmRhinoEventKindUpdateObjectMesh, .start = start_classic},
    {.kind = RasmRhinoEventKindDeleteLayerCheck, .start = start_classic},
    {.kind = RasmRhinoEventKindAliasTable, .start = start_classic},
    {.kind = RasmRhinoEventKindObjectReplaced, .start = start_classic},
    {.kind = RasmRhinoEventKindChangeObjectSelectState, .start = start_notified<CRhinoOnChangeObjectSelectState>},
    {.kind = RasmRhinoEventKindDisplayModeSettingsChanged, .start = start_notified<CRhinoDisplayModeSettingsChanged>},
    {.kind = RasmRhinoEventKindBeforePostReadViewUpdate, .start = start_notified<CRhinoOnBeforePostReadViewUpdate>},
    {.kind = RasmRhinoEventKindModelessUserInterfaceDocChanged, .start = start_notified<CRhinoModelessUserInterfaceDocChanged>},
    {.kind = RasmRhinoEventKindTargetDocChanged, .start = start_notified<CRhinoTargetDocChanged>},
    {.kind = RasmRhinoEventKindUiFileOpen, .start = start_notified<CRhinoUiFileEvent, &file_open_event>},
    {.kind = RasmRhinoEventKindUiFileClosed, .start = start_notified<CRhinoUiFileEvent, &file_closed_event>},
    {.kind = RasmRhinoEventKindUiFileMacroNew, .start = start_notified<CRhinoUiFileEvent, &file_macro_new_event>},
    {.kind = RasmRhinoEventKindUiFileMacroDelete, .start = start_notified<CRhinoUiFileEvent, &file_macro_delete_event>},
    {.kind = RasmRhinoEventKindUiFileMacroModified, .start = start_notified<CRhinoUiFileEvent, &file_macro_modified_event>},
    {.kind = RasmRhinoEventKindLazyTimer, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindRenderingSettingsChanged, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindPostEffectSettingsChanged, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindDisplayUpdateBegin, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindDisplayUpdateEnded, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindUserDataTransformed, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindContentRenaming, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindContentNotesChanging, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindContentNotesChanged, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindContentTagsChanging, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindContentTagsChanged, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindContentSelection, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindContentAutoDeletion, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindContentAddedByUser, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindContentFilterChanged, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindContentBlossomBegin, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindContentBlossomEnd, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindContentGroupIdChanged, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindFactoryAdded, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindAllFactoriesAdded, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindFactoryDeleting, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindFactoryDeleted, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindRhinoSettingsChanged, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindRenderingFinished, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindRenderEngineStateChanged, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindTextureMappingTable, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindModifyObjectTextureMapping, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindCustomRenderMeshesChanged, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindDecalChanged, .start = start_rendering<>},
    {.kind = RasmRhinoEventKindAsynchronousBakingCompleted, .start = start_rendering<&uuidEventAsynchronousBakingCompleted>},
    {.kind = RasmRhinoEventKindPostEffectParamChanged, .start = start_rendering<&uuidEventPostEffectParamChanged>},
    {.kind = RasmRhinoEventKindRenderWindowChannel, .start = start_window<IRhRdkRenderWindow::IEventWatcher::Hints::Channel>},
    {.kind = RasmRhinoEventKindRenderWindowSessionState, .start = start_window<IRhRdkRenderWindow::IEventWatcher::Hints::SessionState>},
    {.kind = RasmRhinoEventKindRenderWindowPostEffectProgress, .start = start_window<IRhRdkRenderWindow::IEventWatcher::Hints::PostEffectProgress>},
    {.kind = RasmRhinoEventKindRenderWindowHistogram, .start = start_window<IRhRdkRenderWindow::IEventWatcher::Hints::Histogram>},
    {.kind = RasmRhinoEventKindRenderWindowPostEffectOnOff, .start = start_window<IRhRdkRenderWindow::IEventWatcher::Hints::PostEffectOnOff>},
});

static_assert(std::ranges::equal(
                  sources, std::views::indices(sources.size()), [](RasmRhinoEventKind kind, std::size_t index) { return std::cmp_equal(std::to_underlying(kind), index); }, &Source::kind)
              && sources.back().kind == RasmRhinoEventKindRenderWindowPostEffectOnOff);

// --- [IDLE]

auto take(Idle& idle, const Watch& watch) -> std::expected<std::reference_wrapper<Watcher>, Refusal> {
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
        idle = std::make_unique<Idle>().release();
    }
}

State::~State() {
    for (const auto entry : subscriptions_->entries()) {
        Watcher& watcher = entry.value.get().watcher;
        watcher.vacate();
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
        watcher.vacate();
        return subscriptions_->remove(handle).transform([&watch, &watcher] { idle->emplace(watch, watcher); });
    });
}

auto State::subscribe(const Watch& watch, Watcher& watcher, const ON_UUID& subject, RasmRhinoEventWatcherCallbacks callbacks) -> std::expected<RasmRhinoHandle, Refusal> {
    const std::expected<RasmRhinoHandle, Refusal> added = subscriptions_->add([this, &watch, &watcher, &subject, callbacks](RasmRhinoHandle handle) {
        return watcher.claim(subscriptions_, handle, subject).transform([&watch, &watcher, callbacks] {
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
