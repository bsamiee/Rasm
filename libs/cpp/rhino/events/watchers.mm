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
#include <initializer_list>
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
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::events {

// --- [TYPES] ---------------------------------------------------------------------------

using Start = auto (*)(RasmRhinoEventKind kind, const ON_UUID& product, RasmRhinoHeadlessFlags headless, const ON_UUID& subject) -> std::expected<std::reference_wrapper<Watcher>, Refusal>;

// --- [CONSTANTS] -----------------------------------------------------------------------

extern "C" const ON_UUID RHINO_UI_FILE_OPEN_EVENT;
extern "C" const ON_UUID RHINO_UI_FILE_CLOSED_EVENT;
extern "C" const ON_UUID RHINO_UI_FILE_MACRO_NEW_EVENT;
extern "C" const ON_UUID RHINO_UI_FILE_MACRO_DELETE_EVENT;
extern "C" const ON_UUID RHINO_UI_FILE_MACRO_MODIFIED_EVENT;

namespace {

constexpr auto notifications = Correspondence{
    Row{RasmRhinoEventKindTransformObject, CRhinoEventWatcherEx::event_type_transform_object},
    Row{RasmRhinoEventKindAfterTransformObject, CRhinoEventWatcherEx::event_type_after_transform_object},
    Row{RasmRhinoEventKindChangeObjectSelectState, CRhinoEventWatcherEx::event_type_change_object_select_state},
    Row{RasmRhinoEventKindSetActiveDetailObject, CRhinoEventWatcherEx::event_type_set_active_detail_object},
    Row{RasmRhinoEventKindDisplayModeChanged, CRhinoEventWatcherEx::event_type_view_display_mode_changed},
    Row{RasmRhinoEventKindDisplayModeSettingsChanged, CRhinoEventWatcherEx::event_type_display_mode_settings_changed},
    Row{RasmRhinoEventKindBeforePostReadViewUpdate, CRhinoEventWatcherEx::event_type_before_post_read_view_update},
    Row{RasmRhinoEventKindAfterPostReadViewUpdate, CRhinoEventWatcherEx::event_type_after_post_read_view_update},
    Row{RasmRhinoEventKindIsIdle, CRhinoEventWatcherEx::event_type_rhino_is_idle},
    Row{RasmRhinoEventKindModelessUserInterfaceDocChanged, CRhinoEventWatcherEx::event_type_modeless_ui_doc_changed},
    Row{RasmRhinoEventKindTargetDocChanged, CRhinoEventWatcherEx::event_type_target_doc_changed},
    Row{RasmRhinoEventKindPlugInSettingsChanged, CRhinoEventWatcherEx::event_type_plug_in_settings_changed},
    Row{RasmRhinoEventKindMainLoop, CRhinoEventWatcherEx::event_type_main_loop},
    Row{RasmRhinoEventKindViewModified, CRhinoEventWatcherEx::event_type_view_modified},
    Row{RasmRhinoEventKindDocUserStringChanged, CRhinoEventWatcherEx::event_type_doc_user_text_changed},
    Row{RasmRhinoEventKindPageViewPropertiesChanged, CRhinoEventWatcherEx::event_type_pageview_properties_changed},
    Row{RasmRhinoEventKindViewEnableDrawingChanged, CRhinoEventWatcherEx::event_type_enable_drawing_changed},
    Row{RasmRhinoEventKindObjectAnalysisModeChanged, CRhinoEventWatcherEx::event_type_rhino_object_analysis_mode_changed},
    Row{RasmRhinoEventKindDocSectionStyleTableChanged, CRhinoEventWatcherEx::event_type_rhinodoc_section_style_table_changed},
    Row{RasmRhinoEventKindDocMarkupTableChanged, CRhinoEventWatcherEx::event_type_rhinodoc_markup_table_changed},
    Row{RasmRhinoEventKindDocMarkupViewChanged, CRhinoEventWatcherEx::event_type_rhinodoc_markup_view_changed},
    Row{RasmRhinoEventKindDocPageViewGroupTableChanged, CRhinoEventWatcherEx::event_type_rhinodoc_pageview_group_table_changed},
    Row{RasmRhinoEventKindWorksessionFile, CRhinoEventWatcherEx::event_type_worksession_file},
};

constexpr auto hints = Correspondence{
    Row{RasmRhinoEventKindRenderWindowChannel, IRhRdkRenderWindow::IEventWatcher::Hints::Channel},
    Row{RasmRhinoEventKindRenderWindowSessionState, IRhRdkRenderWindow::IEventWatcher::Hints::SessionState},
    Row{RasmRhinoEventKindRenderWindowPostEffectProgress, IRhRdkRenderWindow::IEventWatcher::Hints::PostEffectProgress},
    Row{RasmRhinoEventKindRenderWindowHistogram, IRhRdkRenderWindow::IEventWatcher::Hints::Histogram},
    Row{RasmRhinoEventKindRenderWindowPostEffectOnOff, IRhRdkRenderWindow::IEventWatcher::Hints::PostEffectOnOff},
};

constexpr auto identities = [] {
    return Correspondence{
        Row{RasmRhinoEventKindUiFileOpen, RHINO_UI_FILE_OPEN_EVENT},
        Row{RasmRhinoEventKindUiFileClosed, RHINO_UI_FILE_CLOSED_EVENT},
        Row{RasmRhinoEventKindUiFileMacroNew, RHINO_UI_FILE_MACRO_NEW_EVENT},
        Row{RasmRhinoEventKindUiFileMacroDelete, RHINO_UI_FILE_MACRO_DELETE_EVENT},
        Row{RasmRhinoEventKindUiFileMacroModified, RHINO_UI_FILE_MACRO_MODIFIED_EVENT},
        Row{RasmRhinoEventKindAsynchronousBakingCompleted, uuidEventAsynchronousBakingCompleted},
        Row{RasmRhinoEventKindPostEffectParamChanged, uuidEventPostEffectParamChanged},
        Row{RasmRhinoEventKindDecalUserDataTransformed, uuidEventDecalUserDataTransformed},
    };
};

constexpr auto preceding = std::to_array<RasmRhinoEventKind>({
    RasmRhinoEventKindTransformObject,
    RasmRhinoEventKindBeforePostReadViewUpdate,
    RasmRhinoEventKindContentRenaming,
    RasmRhinoEventKindContentNotesChanging,
    RasmRhinoEventKindContentTagsChanging,
    RasmRhinoEventKindContentBlossomBegin,
    RasmRhinoEventKindFactoryDeleting,
});

constexpr auto alias_events = Correspondence{
    Row{RasmRhinoAliasEventAdded, CRhinoEventWatcher::alias_added},
    Row{RasmRhinoAliasEventDeleted, CRhinoEventWatcher::alias_deleted},
    Row{RasmRhinoAliasEventUndeleted, CRhinoEventWatcher::alias_undeleted},
    Row{RasmRhinoAliasEventModified, CRhinoEventWatcher::alias_modified},
    Row{RasmRhinoAliasEventSorted, CRhinoEventWatcher::alias_sorted},
    Row{RasmRhinoAliasEventCurrent, CRhinoEventWatcher::alias_current},
};

constexpr auto rendering_infos = Correspondence{
    Row{RasmRhinoRenderingInfoDithering, CRhRdkEventWatcher::ri_dithering},
    Row{RasmRhinoRenderingInfoCustomReflectiveEnvironment, CRhRdkEventWatcher::ri_custom_reflective_env},
    Row{RasmRhinoRenderingInfoRhinoSettings, CRhRdkEventWatcher::ri_rhino_settings},
    Row{RasmRhinoRenderingInfoRenderChannels, CRhRdkEventWatcher::ri_render_channels},
    Row{RasmRhinoRenderingInfoSafeFrame, CRhRdkEventWatcher::ri_safe_frame},
    Row{RasmRhinoRenderingInfoGroundPlane, CRhRdkEventWatcher::ri_ground_plane},
    Row{RasmRhinoRenderingInfoSkylight, CRhRdkEventWatcher::ri_skylight},
    Row{RasmRhinoRenderingInfoSun, CRhRdkEventWatcher::ri_sun},
    Row{RasmRhinoRenderingInfoBackgroundEnvironment, CRhRdkEventWatcher::ri_background_env},
    Row{RasmRhinoRenderingInfoCustomSkylightEnvironment, CRhRdkEventWatcher::ri_custom_skylight_env},
    Row{RasmRhinoRenderingInfoGammaLinearWorkflow, CRhRdkEventWatcher::ri_gamma_linear_workflow},
    Row{RasmRhinoRenderingInfoPostEffects, CRhRdkEventWatcher::ri_post_effects},
};

constexpr auto render_mesh_changes = Correspondence{
    Row{RasmRhinoRenderMeshChangeSingleObject, CRhRdkEventWatcher::eCRMChanged::kSingleObject},
    Row{RasmRhinoRenderMeshChangeWholeDocument, CRhRdkEventWatcher::eCRMChanged::kWholeDocument},
    Row{RasmRhinoRenderMeshChangeDocumentRenderMeshes, CRhRdkEventWatcher::eCRMChanged::kDocumentRenderMeshes},
};

constexpr auto content_kinds = Correspondence{
    Row{RasmRhinoContentKindUnset, CRhRdkContent::Kinds::Unset},
    Row{RasmRhinoContentKindMaterial, CRhRdkContent::Kinds::Material},
    Row{RasmRhinoContentKindEnvironment, CRhRdkContent::Kinds::Environment},
    Row{RasmRhinoContentKindTexture, CRhRdkContent::Kinds::Texture},
};

constexpr auto registration_in = [](const Pool<Subscription>& subscriptions, RasmRhinoHandle handle) { return registration_of(subscriptions, handle, &Subscription::registration); };

}

// --- [MODELS] --------------------------------------------------------------------------

namespace {

struct Event {
    // --- [FACE]

    std::vector<std::uint32_t> numbers;
    std::vector<RasmRhinoUuid> ids;
    std::vector<std::uint16_t> text;
    RasmRhinoXform xform{};
    RasmRhinoUuid id{};
    std::uint32_t document{};
    std::uint32_t value{};
    std::int32_t index{};
    std::uint8_t flag{};

    auto lent(RasmRhinoEventKind kind, std::span<std::int32_t> layers) const -> RasmRhinoEvent {
        return {
            .xform = xform,
            .ids = ids.data(),
            .numbers = numbers.data(),
            .text = text.data(),
            .layers = layers.data(),
            .id_count = ids.size(),
            .number_count = numbers.size(),
            .text_count = text.size(),
            .layer_count = layers.size(),
            .id = id,
            .document = document,
            .value = value,
            .index = index,
            .kind = kind,
            .flag = flag,
        };
    }

    // --- [DECODING]

    template <typename Object>
    static auto listed(const Object* const* list, int count) -> std::span<const Object* const> {
        return elements_of(list, std::in_range<std::size_t>(count) ? static_cast<std::size_t>(count) : 0U).value_or(std::span<const Object* const>{});
    }

    template <typename... Objects>
    static auto serials(std::span<const Objects* const>... lists) -> std::vector<std::uint32_t> {
        std::vector<std::uint32_t> numbers;
        (numbers.append_range(lists | std::views::transform([](const CRhinoObject* object) { return object->RuntimeSerialNumber(); })), ...);
        return numbers;
    }

    template <typename... Objects>
    static auto document_of(std::span<const Objects* const>... lists) -> std::uint32_t {
        return std::max({(lists.empty() ? 0U : lists.front()->DocumentRuntimeSerialNumber())...});
    }

    static auto instances(const std::same_as<CRhRdkContentArray> auto&... contents) -> std::vector<RasmRhinoUuid> {
        std::vector<RasmRhinoUuid> ids;
        (ids.append_range(contents | std::views::transform([](const CRhRdkContent* content) { return std::bit_cast<RasmRhinoUuid>(content->InstanceId()); })), ...);
        return ids;
    }

    static auto collected(const CRhRdkUuidCollection& collection) -> std::vector<RasmRhinoUuid> {
        CRhRdkUuidCollection walked{collection};
        walked.ResetIterator();
        std::vector<RasmRhinoUuid> ids;
        for (UUID next{}; std::cmp_less(ids.size(), walked.Count()) && walked.Next(next);) {
            ids.push_back(std::bit_cast<RasmRhinoUuid>(next));
        }
        return ids;
    }

    static auto utf16(std::initializer_list<const wchar_t*> strings) -> std::vector<std::uint16_t> {
        std::vector<std::uint16_t> text;
        for (const wchar_t* string : strings) {
            unsigned int status = 0U;
            const auto convert = [string, &status](std::span<std::uint16_t> into) {
                return ON_ConvertWideCharToUTF16(0, string, -1, into.data(), static_cast<int>(into.size()), &status, 0xFFFFFFFFU, ON_UnicodeCodePoint::ON_ReplacementCharacter, nullptr);
            };
            const std::size_t at = text.size();
            const int count = string == nullptr ? 0 : std::max(convert({}), 0);
            text.resize(at + static_cast<std::size_t>(count) + 1U);
            if (count > 0) {
                static_cast<void>(convert(std::span{text}.subspan(at)));
            }
        }
        if (!text.empty()) {
            text.pop_back();
        }
        return text;
    }

    static auto of(const CRhinoObject& object) -> Event { return {.numbers = {object.RuntimeSerialNumber()}, .document = object.DocumentRuntimeSerialNumber()}; }

    static auto of(const CRhRdkContent& content) -> Event { return {.id = std::bit_cast<RasmRhinoUuid>(content.InstanceId()), .document = CRhinoDoc::RuntimeSerialNumber(content.DocumentAssoc())}; }

    static auto of(const CRhRdkContentFactory& factory) -> Event {
        return {.id = std::bit_cast<RasmRhinoUuid>(factory.ContentTypeId()), .value = static_cast<std::uint32_t>(content_kinds.encode(factory.Kind()).value_or(RasmRhinoContentKindUnset))};
    }

    static auto of(const CRhinoOnTransformObject::CParameters& parameters) -> Event {
        const std::span objects = listed(parameters.m_object_list, parameters.m_object_count);
        const std::span grips = listed(parameters.m_grip_list, parameters.m_grip_count);
        return {
            .numbers = serials(objects, grips),
            .xform = std::bit_cast<RasmRhinoXform>(parameters.m_xform),
            .document = document_of(objects, grips),
            .value = parameters.m_transform_event_id,
            .index = static_cast<std::int32_t>(objects.size()),
            .flag = parameters.m_bCopy,
        };
    }

    static auto of(const CRhinoAfterTransformObject::CParameters& parameters) -> Event { return {.value = parameters.m_transform_event_id}; }

    static auto of(const CRhinoOnChangeObjectSelectState::CParameters& parameters) -> Event {
        const std::span selected = listed(parameters.m_object_selected_list, parameters.m_object_selected_count);
        const std::span deselected = listed(parameters.m_object_deselected_list, parameters.m_object_deselected_count);
        return {.numbers = serials(selected, deselected), .document = document_of(selected, deselected), .index = static_cast<std::int32_t>(selected.size())};
    }

    static auto of(const CRhinoOnSetActiveDetailObject::CParameters& parameters) -> Event {
        return {
            .ids = {std::bit_cast<RasmRhinoUuid>(parameters.m_old_active_detail_object_id)},
            .id = std::bit_cast<RasmRhinoUuid>(parameters.m_active_detail_object_id),
            .document = parameters.m_rhino_doc_sn,
            .value = parameters.m_page_view_sn,
        };
    }

    static auto of(const CRhinoDisplayModeChanged::CParameters& parameters) -> Event {
        return {
            .ids = {std::bit_cast<RasmRhinoUuid>(parameters.m_old_display_mode_id)},
            .id = std::bit_cast<RasmRhinoUuid>(parameters.m_changed_display_mode_id),
            .value = CRhinoView::RuntimeSerialNumber(parameters.m_vp == nullptr ? nullptr : parameters.m_vp->ParentView()),
        };
    }

    static auto of(const CRhinoDisplayModeSettingsChanged::CParameters& parameters) -> Event { return {.id = std::bit_cast<RasmRhinoUuid>(parameters.m_changed_display_mode_id)}; }

    static auto of(const CRhinoOnBeforePostReadViewUpdate::CParameters& parameters) -> Event {
        return {.document = parameters.m_fro == nullptr ? 0U : parameters.m_fro->DestinationDocumentSerialNumber(), .flag = parameters.m_fro != nullptr && parameters.m_fro->Merge()};
    }

    static auto of(unsigned int document, const CRhinoOnAfterPostReadViewUpdate::CParameters& parameters) -> Event {
        return {.document = document, .flag = parameters.m_fro != nullptr && parameters.m_fro->Merge()};
    }

    static auto of(const CRhinoIsIdle::CParameters& parameters) -> Event { return {.index = parameters.m_count}; }

    static auto of(const CRhinoModelessUserInterfaceDocChanged::CParameters& parameters) -> Event { return {.value = parameters.m_previous_modeless_ui_rhino_doc_sn}; }

    static auto of(const CRhinoTargetDocChanged::CParameters& parameters) -> Event { return {.value = parameters.m_previous_target_rhino_doc_sn}; }

    static auto of(const CRhinoPlugInSettingsChanged::CParameters& parameters) -> Event { return {.id = std::bit_cast<RasmRhinoUuid>(parameters.PlugInId()), .flag = parameters.ThisRhinoIsSaving()}; }

    static auto of(const CRhinoUiFileEvent::CParameters& parameters) -> Event {
        return {.ids = {std::bit_cast<RasmRhinoUuid>(parameters.ItemId())}, .id = std::bit_cast<RasmRhinoUuid>(parameters.FileId())};
    }

    static auto of(const CRhinoOnMainLoopEvent::CParameters&) -> Event { return {}; }

    static auto of(const CRhinoOnViewModifiedEvent::CParameters& parameters) -> Event { return {.value = parameters.m_view_sn}; }

    static auto of(const CRhinoOnDocUserStringChanged::CParameters& parameters) -> Event {
        return {.text = utf16({parameters.Key()}), .document = CRhinoDoc::RuntimeSerialNumber(parameters.Document())};
    }

    static auto of(const CRhinoOnPageViewPropertiesChanged::CParameters& parameters) -> Event { return {.document = parameters.m_rhino_doc_sn, .value = parameters.m_page_view_sn}; }

    static auto of(const CRhinoOnViewEnableDrawingChanged::CParameters& parameters) -> Event { return {.document = parameters.m_rhino_doc_sn, .flag = parameters.m_drawing_enabled}; }

    static auto of(const CRhinoObjectAnalysisModeChanged::CParameters& parameters) -> Event {
        return {
            .ids = {std::bit_cast<RasmRhinoUuid>(parameters.m_rhino_object_id)},
            .id = std::bit_cast<RasmRhinoUuid>(parameters.m_analysis_mode_id),
            .document = parameters.m_rhino_doc_sn,
            .flag = parameters.m_analysis_mode_enabled,
        };
    }

    static auto of(const CRhinoDocSectionStyleTableChanged::CParameters& parameters) -> Event {
        return {.document = parameters.m_rhino_doc_sn, .value = std::to_underlying(parameters.m_event_type), .index = parameters.m_section_style_index};
    }

    static auto of(const CRhinoDocMarkupTableChanged::CParameters& parameters) -> Event {
        return {.document = parameters.m_rhino_doc_sn, .value = std::to_underlying(parameters.m_event_type), .index = parameters.m_markup_index};
    }

    static auto of(const CRhinoDocMarkupViewChanged::CParameters& parameters) -> Event {
        return {.document = parameters.m_rhino_doc_sn, .value = std::to_underlying(parameters.m_markup_mode), .index = parameters.m_markup_index};
    }

    static auto of(const CRhinoDocPageViewGroupTableChanged::CParameters& parameters) -> Event {
        return {.document = parameters.m_rhino_doc_sn, .value = std::to_underlying(parameters.m_event_type), .index = parameters.m_index};
    }

    static auto of(const CRhinoOnWorksessionFile::CParameters& parameters) -> Event {
        return {
            .numbers = {parameters.WorksessionModelRuntimeSerialNumber()},
            .text = utf16({parameters.FilePath()}),
            .document = CRhinoDoc::RuntimeSerialNumber(parameters.Document()),
            .value = std::to_underlying(parameters.ChangeType()),
        };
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
    Watcher() = default;

    Watcher(const Watcher&) = delete("Rhino calls a watcher at the address it registered, for the life of the process");
    Watcher(Watcher&&) = delete("Rhino calls a watcher at the address it registered, for the life of the process");
    auto operator=(const Watcher&) -> Watcher& = delete("Rhino calls a watcher at the address it registered, for the life of the process");
    auto operator=(Watcher&&) -> Watcher& = delete("Rhino calls a watcher at the address it registered, for the life of the process");

    virtual ~Watcher() = default;

    // --- [CLAIMS]

    virtual auto kind() const -> std::optional<RasmRhinoEventKind> = 0;

    auto claim(std::weak_ptr<Pool<Subscription>> subscriptions, RasmRhinoHandle handle) -> std::expected<void, Refusal> {
        return listen().transform([this, &subscriptions, handle] {
            subscriptions_ = std::move(subscriptions);
            handle_ = handle;
            claims_.fetch_add(1U, std::memory_order_release);
        });
    }

    auto vacate() -> void {
        claims_.fetch_add(1U, std::memory_order_release);
        subscriptions_.reset();
        quiet();
    }

private:
    virtual auto listen() -> std::expected<void, Refusal> = 0;

    virtual auto quiet() -> void = 0;

    std::weak_ptr<Pool<Subscription>> subscriptions_;
    RasmRhinoHandle handle_{};
    std::atomic<std::uint64_t> claims_{0U};

    // --- [DELIVERY]

protected:
    template <std::invocable Build>
        requires std::same_as<std::invoke_result_t<Build&>, Event>
    auto deliver(RasmRhinoEventKind kind, Build build) const -> void {
        if (this->kind() != kind) {
            return;
        }
        if (::RhinoIsMainThread()) {
            static_cast<void>(routed(kind, std::invoke(build), {}));
            return;
        }
        if (std::ranges::contains(preceding, kind)) {
            return;
        }
        post(kind, std::make_shared<const Event>(std::invoke(build)));
    }

    auto routed(RasmRhinoEventKind kind, const Event& event, std::span<std::int32_t> layers) const -> RasmRhinoStatus {
        return ask(subscriptions_, registration_in, handle_, event.lent(kind, layers));
    }

private:
    auto post(RasmRhinoEventKind kind, std::shared_ptr<const Event> event) const -> void {
        const std::uint64_t posted = claims_.load(std::memory_order_acquire);
        const CFRunLoopRef main = CFRunLoopGetMain();
        CFRunLoopPerformBlock(main, kCFRunLoopCommonModes, ^{
            if (claims_.load(std::memory_order_acquire) == posted) {
                static_cast<void>(routed(kind, *event, {}));
            }
        });
        CFRunLoopWakeUp(main);
    }
};

namespace {

class Classic final : public CRhinoEventWatcher, public Watcher {
public:
    Classic(RasmRhinoEventKind kind, bool documents, bool application)
        : CRhinoEventWatcher{documents, application}, kind_{kind} {}

    auto kind() const -> std::optional<RasmRhinoEventKind> override { return kind_; }

    // --- [EVENTS]

    void OnUpdateObjectMesh(CRhinoDoc& doc, CRhinoObject& object, ON::mesh_type mesh_type) override {
        deliver(RasmRhinoEventKindUpdateObjectMesh,
                [&doc, &object, mesh_type] { return Event{.numbers = {object.RuntimeSerialNumber()}, .document = doc.RuntimeSerialNumber(), .value = static_cast<std::uint32_t>(mesh_type)}; });
    }

    auto DeleteLayerCheck(CRhinoDoc& doc, ON_SimpleArray<int>& layer_index_list, bool quiet) -> int override {
        if (kind_ != RasmRhinoEventKindDeleteLayerCheck) {
            return CRhinoEventWatcher::DeleteLayerCheck(doc, layer_index_list, quiet);
        }
        if (!::RhinoIsMainThread()) {
            return 0;
        }
        std::vector<std::int32_t> staged = layer_index_list | std::ranges::to<std::vector>();
        const RasmRhinoStatus status = routed(RasmRhinoEventKindDeleteLayerCheck, Event{.document = doc.RuntimeSerialNumber(), .flag = quiet}, staged);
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
        if (const std::optional<RasmRhinoAliasEvent> encoded = alias_events.encode(event)) {
            deliver(RasmRhinoEventKindAliasTable, [aliased = *encoded, alias_index, old_settings] {
                return Event{
                    .text = old_settings == nullptr ? std::vector<std::uint16_t>{} : Event::utf16({old_settings->m_alias.Array(), old_settings->m_macro.Array()}),
                    .value = static_cast<std::uint32_t>(aliased),
                    .index = alias_index,
                };
            });
        }
    }

    void OnObjectReplaced(unsigned int rhino_doc_serial_number, unsigned int deleted_object_sn, unsigned int added_object_sn) override {
        deliver(RasmRhinoEventKindObjectReplaced,
                [rhino_doc_serial_number, deleted_object_sn, added_object_sn] { return Event{.numbers = {deleted_object_sn, added_object_sn}, .document = rhino_doc_serial_number}; });
    }

private:
    auto listen() -> std::expected<void, Refusal> override {
        Enable(true);
        return require(IsEnabled(), Refusal::Declined);
    }

    auto quiet() -> void override { Enable(false); }

    RasmRhinoEventKind kind_;
};

class Rendering final : public CRhRdkEventWatcher, public Watcher {
public:
    explicit Rendering(RasmRhinoEventKind kind)
        : CRhRdkEventWatcher{false}, kind_{kind} {}

    auto kind() const -> std::optional<RasmRhinoEventKind> override { return kind_; }

    // --- [DOCUMENTS]

    void OnLazyTimer() override {
        deliver(RasmRhinoEventKindLazyTimer, [] { return Event{}; });
    }

    void OnRenderingSettingsChanged(const CRhRdkDocument& rdkDoc, rendering_info info, const void*) override {
        if (const std::optional<RasmRhinoRenderingInfo> encoded = rendering_infos.encode(info)) {
            deliver(RasmRhinoEventKindRenderingSettingsChanged, [&rdkDoc, setting = *encoded] { return Event{.document = rdkDoc.RhinoDocSerial(), .value = static_cast<std::uint32_t>(setting)}; });
        }
    }

    void OnPostEffectSettingsChanged(const CRhRdkDocument& rdkDoc, const void*) override {
        deliver(RasmRhinoEventKindPostEffectSettingsChanged, [&rdkDoc] { return Event{.document = rdkDoc.RhinoDocSerial()}; });
    }

    void OnDisplayUpdateBegin() override {
        deliver(RasmRhinoEventKindDisplayUpdateBegin, [] { return Event{}; });
    }

    void OnDisplayUpdateEnded() override {
        deliver(RasmRhinoEventKindDisplayUpdateEnded, [] { return Event{}; });
    }

    void OnUndoRedoBegin(CRhinoDoc& doc) override {
        deliver(RasmRhinoEventKindUndoRedoBegin, [&doc] { return Event{.document = doc.RuntimeSerialNumber()}; });
    }

    void OnUserDataTransformed(const CRhinoObject& obj) override {
        deliver(RasmRhinoEventKindUserDataTransformed, [&obj] { return Event::of(obj); });
    }

    void OnSelectionChanged(const CRhRdkDocument& rdkDoc) override {
        deliver(RasmRhinoEventKindSelectionChanged, [&rdkDoc] { return Event{.document = rdkDoc.RhinoDocSerial()}; });
    }

    void OnRhinoSettingsChanged(const CRhRdkDocument& rdkDoc) override {
        deliver(RasmRhinoEventKindRhinoSettingsChanged, [&rdkDoc] { return Event{.document = rdkDoc.RhinoDocSerial()}; });
    }

    // --- [CONTENTS]

    void OnContentRenaming(const CRhRdkContent& content) override {
        deliver(RasmRhinoEventKindContentRenaming, [&content] { return Event::of(content); });
    }

    void OnContentNotesChanging(const CRhRdkContent& content) override {
        deliver(RasmRhinoEventKindContentNotesChanging, [&content] { return Event::of(content); });
    }

    void OnContentNotesChanged(const CRhRdkContent& content) override {
        deliver(RasmRhinoEventKindContentNotesChanged, [&content] { return Event::of(content); });
    }

    void OnContentTagsChanging(const CRhRdkContent& content) override {
        deliver(RasmRhinoEventKindContentTagsChanging, [&content] { return Event::of(content); });
    }

    void OnContentTagsChanged(const CRhRdkContent& content) override {
        deliver(RasmRhinoEventKindContentTagsChanged, [&content] { return Event::of(content); });
    }

    void OnContentSelection(const CRhRdkContentArray& aContentSel, const CRhRdkContentArray& aContentEdit, const UUID& uuidEditor) override {
        deliver(RasmRhinoEventKindContentSelection, [&aContentSel, &aContentEdit, &uuidEditor] {
            return Event{.ids = Event::instances(aContentSel, aContentEdit), .id = std::bit_cast<RasmRhinoUuid>(uuidEditor), .index = aContentSel.Count()};
        });
    }

    void OnContentAutoDeletion(const CRhRdkDocument& rdkDoc, const CRhRdkContent& content, AutoDeletionStateChange change) override {
        deliver(RasmRhinoEventKindContentAutoDeletion, [&rdkDoc, &content, change] {
            return Event{.id = std::bit_cast<RasmRhinoUuid>(content.InstanceId()), .document = rdkDoc.RhinoDocSerial(), .flag = change == AutoDeletionStateChange::Enter};
        });
    }

    void OnContentAddedByUser(const CRhRdkDocument& rdkDoc, const CRhRdkContentArray& aContent, bool bNameWasLoaded) override {
        deliver(RasmRhinoEventKindContentAddedByUser,
                [&rdkDoc, &aContent, bNameWasLoaded] { return Event{.ids = Event::instances(aContent), .document = rdkDoc.RhinoDocSerial(), .flag = bNameWasLoaded}; });
    }

    void OnContentFilterChanged(const CRhRdkDocument& rdkDoc, const CRhRdkUuidCollection& excludedRenderEngines) override {
        deliver(RasmRhinoEventKindContentFilterChanged, [&rdkDoc, &excludedRenderEngines] { return Event{.ids = Event::collected(excludedRenderEngines), .document = rdkDoc.RhinoDocSerial()}; });
    }

    void OnContentBlossomBegin(const CRhRdkBasicMaterial& v4Material) override {
        deliver(RasmRhinoEventKindContentBlossomBegin, [&v4Material] { return Event::of(v4Material); });
    }

    void OnContentBlossomEnd(const CRhRdkBasicMaterial* pBlossom) override {
        deliver(RasmRhinoEventKindContentBlossomEnd, [pBlossom] { return pBlossom == nullptr ? Event{} : Event::of(*pBlossom); });
    }

    void OnContentGroupIdChanged(const CRhRdkContent& content, const UUID& uuidGroupNew, const UUID& uuidGroupOld) override {
        deliver(RasmRhinoEventKindContentGroupIdChanged, [&content, &uuidGroupNew, &uuidGroupOld] {
            return Event{
                .ids = {std::bit_cast<RasmRhinoUuid>(uuidGroupNew), std::bit_cast<RasmRhinoUuid>(uuidGroupOld)},
                .id = std::bit_cast<RasmRhinoUuid>(content.InstanceId()),
                .document = CRhinoDoc::RuntimeSerialNumber(content.DocumentAssoc()),
            };
        });
    }

    // --- [FACTORIES]

    void OnFactoryAdded(const CRhRdkContentFactory& factory) override {
        deliver(RasmRhinoEventKindFactoryAdded, [&factory] { return Event::of(factory); });
    }

    void OnAllFactoriesAdded() override {
        deliver(RasmRhinoEventKindAllFactoriesAdded, [] { return Event{}; });
    }

    void OnFactoryDeleting(const CRhRdkContentFactory& factory) override {
        deliver(RasmRhinoEventKindFactoryDeleting, [&factory] { return Event::of(factory); });
    }

    void OnFactoryDeleted(CRhRdkContent::Kinds deleted) override {
        if (const std::optional<RasmRhinoContentKind> encoded = content_kinds.encode(deleted)) {
            deliver(RasmRhinoEventKindFactoryDeleted, [content = *encoded] { return Event{.value = static_cast<std::uint32_t>(content)}; });
        }
    }

    // --- [RENDERING]

    void OnRenderingFinished(const IRhRdkRenderSession& session, bool bSuccess) override {
        deliver(RasmRhinoEventKindRenderingFinished,
                [&session, bSuccess] { return Event{.id = std::bit_cast<RasmRhinoUuid>(session.RenderSessionId()), .document = session.RhinoDocSerialNumber(), .flag = bSuccess}; });
    }

    void OnRenderEngineStateChanged(bool bBusy) override {
        deliver(RasmRhinoEventKindRenderEngineStateChanged, [bBusy] { return Event{.flag = bBusy}; });
    }

    void OnCustomEvent(const UUID& uuidCode, void*) override {
        if (const std::optional<RasmRhinoEventKind> custom = identities().encode(uuidCode)) {
            deliver(*custom, [] { return Event{}; });
        }
    }

    // --- [OBJECTS]

    void TextureMappingTableEvent(const CRhRdkDocument& rdkDoc, const ON_TextureMapping& mapping) override {
        deliver(RasmRhinoEventKindTextureMappingTable, [&rdkDoc, &mapping] { return Event{.id = std::bit_cast<RasmRhinoUuid>(mapping.Id()), .document = rdkDoc.RhinoDocSerial()}; });
    }

    void OnModifyObjectTextureMapping(const CRhRdkDocument&, const CRhinoObject& obj) override {
        deliver(RasmRhinoEventKindModifyObjectTextureMapping, [&obj] { return Event::of(obj); });
    }

    void OnCustomRenderMeshesChanged(const CRhRdkDocument& rdkDoc, const CRhinoObject* pObject, eCRMChanged crmc) override {
        if (const std::optional<RasmRhinoRenderMeshChange> encoded = render_mesh_changes.encode(crmc)) {
            deliver(RasmRhinoEventKindCustomRenderMeshesChanged, [&rdkDoc, pObject, change = *encoded] {
                return Event{
                    .numbers = pObject == nullptr ? std::vector<std::uint32_t>{} : std::vector{pObject->RuntimeSerialNumber()},
                    .document = rdkDoc.RhinoDocSerial(),
                    .value = static_cast<std::uint32_t>(change),
                };
            });
        }
    }

    void OnDecalAdded(const CRhinoObject& obj, const IRhRdkDecal& decal) override {
        deliver(RasmRhinoEventKindDecalAdded, [&obj, &decal] { return Event{.numbers = {obj.RuntimeSerialNumber()}, .document = obj.DocumentRuntimeSerialNumber(), .value = decal.CRC()}; });
    }

    void OnDecalDeleted(const CRhinoObject& obj, RDK_DECAL_CRC old_decal_crc) override {
        deliver(RasmRhinoEventKindDecalDeleted, [&obj, old_decal_crc] { return Event{.numbers = {obj.RuntimeSerialNumber()}, .document = obj.DocumentRuntimeSerialNumber(), .value = old_decal_crc}; });
    }

    void OnDecalModified(const CRhinoObject& obj, const IRhRdkDecal& decal, RDK_DECAL_CRC old_decal_crc) override {
        deliver(RasmRhinoEventKindDecalModified,
                [&obj, &decal, old_decal_crc] { return Event{.numbers = {obj.RuntimeSerialNumber(), old_decal_crc}, .document = obj.DocumentRuntimeSerialNumber(), .value = decal.CRC()}; });
    }

private:
    auto listen() -> std::expected<void, Refusal> override {
        Enable(true);
        return require(IsEnabled(), Refusal::Declined);
    }

    auto quiet() -> void override { Enable(false); }

    RasmRhinoEventKind kind_;
};

template <typename Notification>
class Notifying : public Notification, public Watcher {
public:
    using Notification::Notification;

    auto kind() const -> std::optional<RasmRhinoEventKind> override {
        if constexpr (requires(const Notification& watcher) { watcher.EventId(); }) {
            return identities().encode(this->EventId());
        } else {
            return notifications.encode(this->m_event_type);
        }
    }

private:
    auto listen() -> std::expected<void, Refusal> override {
        this->Enable(true);
        return require(this->IsEnabled(), Refusal::Declined);
    }

    auto quiet() -> void override { this->Enable(false); }
};

template <typename Notification>
class Notified final : public Notifying<Notification> {
public:
    using Notifying<Notification>::Notifying;

    void Notify(const typename Notification::CParameters& params) override {
        if (const std::optional<RasmRhinoEventKind> own = this->kind()) {
            this->deliver(*own, [&params] { return Event::of(params); });
        }
    }
};

template <>
class Notified<CRhinoOnAfterPostReadViewUpdate> final : public Notifying<CRhinoOnAfterPostReadViewUpdate> {
public:
    using Notifying::Notifying;

    void Notify(unsigned int document_runtime_serial_number, const CParameters& params) override {
        deliver(RasmRhinoEventKindAfterPostReadViewUpdate, [document_runtime_serial_number, &params] { return Event::of(document_runtime_serial_number, params); });
    }
};

class Window final : public IRhRdkRenderWindow::IEventWatcher, public Watcher {
public:
    Window(RasmRhinoEventKind kind, const ON_UUID& session)
        : kind_{kind}, session_{std::bit_cast<RasmRhinoUuid>(session)} {}

    auto kind() const -> std::optional<RasmRhinoEventKind> override { return kind_; }

    // --- [EVENTS]

    void OnRenderWindowEvent(Hints hint) override {
        if (const std::optional<RasmRhinoEventKind> hinted = hints.encode(hint)) {
            deliver(*hinted, [session = session_] { return Event{.id = session}; });
        }
    }

    auto EVF(const wchar_t*, void*) -> void* override { return nullptr; }

private:
    auto listen() -> std::expected<void, Refusal> override { return {}; }

    auto quiet() -> void override {}

    RasmRhinoEventKind kind_;
    RasmRhinoUuid session_;
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [STARTS]

auto start_watcher(RasmRhinoEventKind kind, const ON_UUID&, RasmRhinoHeadlessFlags headless, const ON_UUID& subject) -> std::expected<std::reference_wrapper<Watcher>, Refusal> {
    return require(ON_UuidIsNil(subject), Refusal::Invalid).transform([kind, headless] {
        auto made = std::make_unique<Classic>(kind, has_flag(headless, RasmRhinoHeadlessFlagBitsDocuments), has_flag(headless, RasmRhinoHeadlessFlagBitsApplication));
        made->Register();
        return std::reference_wrapper<Watcher>{*made.release()};
    });
}

template <typename Notification>
auto start_notified(RasmRhinoEventKind kind, const ON_UUID& product, RasmRhinoHeadlessFlags headless, const ON_UUID& subject) -> std::expected<std::reference_wrapper<Watcher>, Refusal> {
    using Defined = Notified<Notification>;
    return require(ON_UuidIsNil(subject), Refusal::Invalid)
        .and_then([&] -> std::expected<std::unique_ptr<Defined>, Refusal> {
            if constexpr (std::constructible_from<Defined, ON_UUID, bool, bool>) {
                return std::make_unique<Defined>(product, has_flag(headless, RasmRhinoHeadlessFlagBitsDocuments), has_flag(headless, RasmRhinoHeadlessFlagBitsApplication));
            } else if constexpr (std::constructible_from<Defined, ON_UUID, ON_UUID>) {
                return require(headless == 0U, Refusal::Unsupported).and_then([kind] { return identities().decode(kind); }).transform([&product](const ON_UUID& event) {
                    return std::make_unique<Defined>(product, event);
                });
            } else {
                return require(headless == 0U, Refusal::Unsupported).transform([&product] { return std::make_unique<Defined>(product); });
            }
        })
        .and_then([kind](std::unique_ptr<Defined> made) {
            return require(made->kind() == kind, Refusal::Mismatched).and_then([&made] { return require(made->Register(), Refusal::Declined); }).transform([&made] {
                return std::reference_wrapper<Watcher>{*made.release()};
            });
        });
}

auto start_rendering(RasmRhinoEventKind kind, const ON_UUID&, RasmRhinoHeadlessFlags headless, const ON_UUID& subject) -> std::expected<std::reference_wrapper<Watcher>, Refusal> {
    return require(headless == 0U, Refusal::Unsupported).and_then([&subject] { return require(ON_UuidIsNil(subject), Refusal::Invalid); }).transform([kind] {
        return std::reference_wrapper<Watcher>{*std::make_unique<Rendering>(kind).release()};
    });
}

auto start_window(RasmRhinoEventKind kind, const ON_UUID&, RasmRhinoHeadlessFlags headless, const ON_UUID& subject) -> std::expected<std::reference_wrapper<Watcher>, Refusal> {
    return require(headless == 0U, Refusal::Unsupported)
        .and_then([&subject] { return present(::RhRdkFindRenderWindow(subject), Refusal::Missing); })
        .transform([kind, &subject](IRhRdkRenderWindow& window) {
            auto made = std::make_unique<Window>(kind, subject);
            window.RegisterEventWatcher(*made);
            return std::reference_wrapper<Watcher>{*made.release()};
        });
}

// --- [SOURCES]

constexpr auto sources = std::to_array<Source>({
    {.kind = RasmRhinoEventKindUpdateObjectMesh, .start = start_watcher},
    {.kind = RasmRhinoEventKindDeleteLayerCheck, .start = start_watcher},
    {.kind = RasmRhinoEventKindAliasTable, .start = start_watcher},
    {.kind = RasmRhinoEventKindObjectReplaced, .start = start_watcher},
    {.kind = RasmRhinoEventKindTransformObject, .start = start_notified<CRhinoOnTransformObject>},
    {.kind = RasmRhinoEventKindAfterTransformObject, .start = start_notified<CRhinoAfterTransformObject>},
    {.kind = RasmRhinoEventKindChangeObjectSelectState, .start = start_notified<CRhinoOnChangeObjectSelectState>},
    {.kind = RasmRhinoEventKindSetActiveDetailObject, .start = start_notified<CRhinoOnSetActiveDetailObject>},
    {.kind = RasmRhinoEventKindDisplayModeChanged, .start = start_notified<CRhinoDisplayModeChanged>},
    {.kind = RasmRhinoEventKindDisplayModeSettingsChanged, .start = start_notified<CRhinoDisplayModeSettingsChanged>},
    {.kind = RasmRhinoEventKindBeforePostReadViewUpdate, .start = start_notified<CRhinoOnBeforePostReadViewUpdate>},
    {.kind = RasmRhinoEventKindAfterPostReadViewUpdate, .start = start_notified<CRhinoOnAfterPostReadViewUpdate>},
    {.kind = RasmRhinoEventKindIsIdle, .start = start_notified<CRhinoIsIdle>},
    {.kind = RasmRhinoEventKindModelessUserInterfaceDocChanged, .start = start_notified<CRhinoModelessUserInterfaceDocChanged>},
    {.kind = RasmRhinoEventKindTargetDocChanged, .start = start_notified<CRhinoTargetDocChanged>},
    {.kind = RasmRhinoEventKindPlugInSettingsChanged, .start = start_notified<CRhinoPlugInSettingsChanged>},
    {.kind = RasmRhinoEventKindUiFileOpen, .start = start_notified<CRhinoUiFileEvent>},
    {.kind = RasmRhinoEventKindUiFileClosed, .start = start_notified<CRhinoUiFileEvent>},
    {.kind = RasmRhinoEventKindUiFileMacroNew, .start = start_notified<CRhinoUiFileEvent>},
    {.kind = RasmRhinoEventKindUiFileMacroDelete, .start = start_notified<CRhinoUiFileEvent>},
    {.kind = RasmRhinoEventKindUiFileMacroModified, .start = start_notified<CRhinoUiFileEvent>},
    {.kind = RasmRhinoEventKindMainLoop, .start = start_notified<CRhinoOnMainLoopEvent>},
    {.kind = RasmRhinoEventKindViewModified, .start = start_notified<CRhinoOnViewModifiedEvent>},
    {.kind = RasmRhinoEventKindDocUserStringChanged, .start = start_notified<CRhinoOnDocUserStringChanged>},
    {.kind = RasmRhinoEventKindPageViewPropertiesChanged, .start = start_notified<CRhinoOnPageViewPropertiesChanged>},
    {.kind = RasmRhinoEventKindViewEnableDrawingChanged, .start = start_notified<CRhinoOnViewEnableDrawingChanged>},
    {.kind = RasmRhinoEventKindObjectAnalysisModeChanged, .start = start_notified<CRhinoObjectAnalysisModeChanged>},
    {.kind = RasmRhinoEventKindDocSectionStyleTableChanged, .start = start_notified<CRhinoDocSectionStyleTableChanged>},
    {.kind = RasmRhinoEventKindDocMarkupTableChanged, .start = start_notified<CRhinoDocMarkupTableChanged>},
    {.kind = RasmRhinoEventKindDocMarkupViewChanged, .start = start_notified<CRhinoDocMarkupViewChanged>},
    {.kind = RasmRhinoEventKindDocPageViewGroupTableChanged, .start = start_notified<CRhinoDocPageViewGroupTableChanged>},
    {.kind = RasmRhinoEventKindWorksessionFile, .start = start_notified<CRhinoOnWorksessionFile>},
    {.kind = RasmRhinoEventKindLazyTimer, .start = start_rendering},
    {.kind = RasmRhinoEventKindRenderingSettingsChanged, .start = start_rendering},
    {.kind = RasmRhinoEventKindPostEffectSettingsChanged, .start = start_rendering},
    {.kind = RasmRhinoEventKindDisplayUpdateBegin, .start = start_rendering},
    {.kind = RasmRhinoEventKindDisplayUpdateEnded, .start = start_rendering},
    {.kind = RasmRhinoEventKindUndoRedoBegin, .start = start_rendering},
    {.kind = RasmRhinoEventKindUserDataTransformed, .start = start_rendering},
    {.kind = RasmRhinoEventKindSelectionChanged, .start = start_rendering},
    {.kind = RasmRhinoEventKindContentRenaming, .start = start_rendering},
    {.kind = RasmRhinoEventKindContentNotesChanging, .start = start_rendering},
    {.kind = RasmRhinoEventKindContentNotesChanged, .start = start_rendering},
    {.kind = RasmRhinoEventKindContentTagsChanging, .start = start_rendering},
    {.kind = RasmRhinoEventKindContentTagsChanged, .start = start_rendering},
    {.kind = RasmRhinoEventKindContentSelection, .start = start_rendering},
    {.kind = RasmRhinoEventKindContentAutoDeletion, .start = start_rendering},
    {.kind = RasmRhinoEventKindContentAddedByUser, .start = start_rendering},
    {.kind = RasmRhinoEventKindContentFilterChanged, .start = start_rendering},
    {.kind = RasmRhinoEventKindContentBlossomBegin, .start = start_rendering},
    {.kind = RasmRhinoEventKindContentBlossomEnd, .start = start_rendering},
    {.kind = RasmRhinoEventKindContentGroupIdChanged, .start = start_rendering},
    {.kind = RasmRhinoEventKindFactoryAdded, .start = start_rendering},
    {.kind = RasmRhinoEventKindAllFactoriesAdded, .start = start_rendering},
    {.kind = RasmRhinoEventKindFactoryDeleting, .start = start_rendering},
    {.kind = RasmRhinoEventKindFactoryDeleted, .start = start_rendering},
    {.kind = RasmRhinoEventKindRhinoSettingsChanged, .start = start_rendering},
    {.kind = RasmRhinoEventKindRenderingFinished, .start = start_rendering},
    {.kind = RasmRhinoEventKindRenderEngineStateChanged, .start = start_rendering},
    {.kind = RasmRhinoEventKindTextureMappingTable, .start = start_rendering},
    {.kind = RasmRhinoEventKindModifyObjectTextureMapping, .start = start_rendering},
    {.kind = RasmRhinoEventKindCustomRenderMeshesChanged, .start = start_rendering},
    {.kind = RasmRhinoEventKindDecalAdded, .start = start_rendering},
    {.kind = RasmRhinoEventKindDecalDeleted, .start = start_rendering},
    {.kind = RasmRhinoEventKindDecalModified, .start = start_rendering},
    {.kind = RasmRhinoEventKindAsynchronousBakingCompleted, .start = start_rendering},
    {.kind = RasmRhinoEventKindPostEffectParamChanged, .start = start_rendering},
    {.kind = RasmRhinoEventKindDecalUserDataTransformed, .start = start_rendering},
    {.kind = RasmRhinoEventKindRenderWindowChannel, .start = start_window},
    {.kind = RasmRhinoEventKindRenderWindowSessionState, .start = start_window},
    {.kind = RasmRhinoEventKindRenderWindowPostEffectProgress, .start = start_window},
    {.kind = RasmRhinoEventKindRenderWindowHistogram, .start = start_window},
    {.kind = RasmRhinoEventKindRenderWindowPostEffectOnOff, .start = start_window},
});

static_assert(std::ranges::equal(
                  sources, std::views::indices(sources.size()), [](RasmRhinoEventKind kind, std::size_t index) { return std::cmp_equal(std::to_underlying(kind), index); }, &Source::kind)
              && sources.back().kind == RasmRhinoEventKindRenderWindowPostEffectOnOff);

// --- [IDLE]

auto taken(Idle& idle, const Watch& watch) -> std::expected<std::reference_wrapper<Watcher>, Refusal> {
    const auto found = idle.find(watch);
    if (found != idle.end()) {
        const std::reference_wrapper<Watcher> watcher = found->second;
        idle.erase(found);
        return watcher;
    }
    const auto source = std::ranges::find(sources, watch.kind, &Source::kind);
    return source == sources.end() ? std::unexpected{Refusal::Invalid} : source->start(watch.kind, std::bit_cast<ON_UUID>(watch.product), watch.headless, std::bit_cast<ON_UUID>(watch.subject));
}

auto idled(Idle& idle, const Watch& watch, Watcher& watcher) -> void {
    watcher.vacate();
    idle.emplace(watch, watcher);
}

}

// --- [STATE]

State::State(const ON_UUID& product)
    : product_{std::bit_cast<std::array<std::uint8_t, sizeof(ON_UUID)>>(product)}, subscriptions_{std::make_shared<Pool<Subscription>>()} {
    if (idle_ == nullptr) {
        idle_ = std::make_unique<Idle>().release();
    }
}

State::~State() {
    for (const auto& entry : subscriptions_->entries()) {
        idled(*idle_, entry.value.get().watch, entry.value.get().watcher);
    }
}

auto State::watch(RasmRhinoEventKind kind, RasmRhinoHeadlessFlags headless, const ON_UUID& subject, RasmRhinoEventWatcherCallbacks callbacks) -> std::expected<RasmRhinoHandle, Refusal> {
    return flag_set_of<RasmRhinoHeadlessFlagBitsDocuments, RasmRhinoHeadlessFlagBitsApplication>(headless).and_then([this, kind, &subject, callbacks](RasmRhinoHeadlessFlags flags) {
        const Watch watch{.product = product_, .subject = std::bit_cast<std::array<std::uint8_t, sizeof(ON_UUID)>>(subject), .kind = kind, .headless = flags};
        return taken(*idle_, watch).and_then([this, &watch, callbacks](Watcher& watcher) {
            const std::expected<RasmRhinoHandle, Refusal> added = subscriptions_->add([this, &watch, &watcher, callbacks](RasmRhinoHandle handle) {
                return watcher.claim(subscriptions_, handle).transform([&watch, &watcher, callbacks] {
                    return Subscription{.registration = Registration{callbacks}, .watch = watch, .watcher = watcher};
                });
            });
            if (!added) {
                idled(*idle_, watch, watcher);
            }
            return added;
        });
    });
}

auto State::release(RasmRhinoHandle handle) -> std::expected<void, Refusal> {
    return subscriptions_->find(handle).and_then([this, handle](Subscription& held) {
        const Watch watch = held.watch;
        Watcher& watcher = held.watcher;
        watcher.vacate();
        return subscriptions_->remove(handle).transform([&watch, &watcher] { idle_->emplace(watch, watcher); });
    });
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
