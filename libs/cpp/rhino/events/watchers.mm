#include <rasm/rhino/events.h>

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <utility>
#include <variant>
#include <vector>

#include "../scripting/interop.hpp"
#include "../scripting/session.hpp"
#include "state.hpp"

// --- [MODELS] --------------------------------------------------------------------------

namespace rasm::rhino::events {

namespace {

struct Headless {
    bool documents;
    bool application;
};

}

}

// --- [SERVICES] ------------------------------------------------------------------------

namespace rasm::rhino::events {

// --- [DECODING]

namespace {

auto watch_of(RasmRhinoEventKind kind, RasmRhinoHeadless headless) -> std::expected<Watch, Refusal> {
    switch (kind) {
    case RasmRhinoEventKindUpdateObjectMesh:
    case RasmRhinoEventKindDeleteLayerCheck:
    case RasmRhinoEventKindAliasTable:
        return Watch{.watcher = Watcher::EventWatcher, .headless = headless};
    case RasmRhinoEventKindRenderingSettingsChanged:
    case RasmRhinoEventKindPostEffectSettingsChanged:
    case RasmRhinoEventKindDisplayUpdateBegin:
    case RasmRhinoEventKindDisplayUpdateEnded:
    case RasmRhinoEventKindContentNotesChanging:
    case RasmRhinoEventKindContentNotesChanged:
    case RasmRhinoEventKindContentTagsChanging:
    case RasmRhinoEventKindContentTagsChanged:
    case RasmRhinoEventKindRenderingFinished:
    case RasmRhinoEventKindRenderEngineStateChanged:
    case RasmRhinoEventKindModifyObjectTextureMapping:
    case RasmRhinoEventKindDecalAdded:
    case RasmRhinoEventKindDecalDeleted:
    case RasmRhinoEventKindDecalModified:
        return headless == RasmRhinoHeadlessNone ? std::expected<Watch, Refusal>{Watch{.watcher = Watcher::RdkEventWatcher, .headless = headless}} : std::unexpected{Refusal::Mismatched};
    case RasmRhinoEventKindDisplayModeSettingsChanged:
        return Watch{.watcher = Watcher::DisplayModeSettingsChanged, .headless = headless};
    case RasmRhinoEventKindBeforePostReadViewUpdate:
        return Watch{.watcher = Watcher::OnBeforePostReadViewUpdate, .headless = headless};
    }
    return std::unexpected{Refusal::Invalid};
}

auto headless_of(RasmRhinoHeadless headless) -> std::expected<Headless, Refusal> {
    switch (headless) {
    case RasmRhinoHeadlessNone:
        return Headless{.documents = false, .application = false};
    case RasmRhinoHeadlessDocuments:
        return Headless{.documents = true, .application = false};
    case RasmRhinoHeadlessApplication:
        return Headless{.documents = false, .application = true};
    case RasmRhinoHeadlessDocumentsAndApplication:
        return Headless{.documents = true, .application = true};
    }
    return std::unexpected{Refusal::Invalid};
}

auto mesh_type_of(ON::mesh_type mesh_type) -> std::optional<RasmRhinoMeshType> {
    switch (mesh_type) {
    case ON::default_mesh:
        return RasmRhinoMeshTypeDefault;
    case ON::render_mesh:
        return RasmRhinoMeshTypeRender;
    case ON::analysis_mesh:
        return RasmRhinoMeshTypeAnalysis;
    case ON::preview_mesh:
        return RasmRhinoMeshTypePreview;
    case ON::any_mesh:
        return RasmRhinoMeshTypeAny;
    }
    return std::nullopt;
}

auto alias_event_of(CRhinoEventWatcher::alias_event event) -> std::optional<RasmRhinoAliasEvent> {
    switch (event) {
    case CRhinoEventWatcher::alias_added:
        return RasmRhinoAliasEventAdded;
    case CRhinoEventWatcher::alias_deleted:
        return RasmRhinoAliasEventDeleted;
    case CRhinoEventWatcher::alias_undeleted:
        return RasmRhinoAliasEventUndeleted;
    case CRhinoEventWatcher::alias_modified:
        return RasmRhinoAliasEventModified;
    case CRhinoEventWatcher::alias_sorted:
        return RasmRhinoAliasEventSorted;
    case CRhinoEventWatcher::alias_current:
        return RasmRhinoAliasEventCurrent;
    }
    return std::nullopt;
}

auto rendering_info_of(CRhRdkEventWatcher::rendering_info info) -> std::optional<RasmRhinoRenderingInfo> {
    switch (info) {
    case CRhRdkEventWatcher::ri_dithering:
        return RasmRhinoRenderingInfoDithering;
    case CRhRdkEventWatcher::ri_custom_reflective_env:
        return RasmRhinoRenderingInfoCustomReflectiveEnvironment;
    case CRhRdkEventWatcher::ri_rhino_settings:
        return RasmRhinoRenderingInfoRhinoSettings;
    case CRhRdkEventWatcher::ri_render_channels:
        return RasmRhinoRenderingInfoRenderChannels;
    case CRhRdkEventWatcher::ri_safe_frame:
        return RasmRhinoRenderingInfoSafeFrame;
    case CRhRdkEventWatcher::ri_ground_plane:
        return RasmRhinoRenderingInfoGroundPlane;
    case CRhRdkEventWatcher::ri_skylight:
        return RasmRhinoRenderingInfoSkylight;
    case CRhRdkEventWatcher::ri_sun:
        return RasmRhinoRenderingInfoSun;
    case CRhRdkEventWatcher::ri_background_env:
        return RasmRhinoRenderingInfoBackgroundEnvironment;
    case CRhRdkEventWatcher::ri_custom_skylight_env:
        return RasmRhinoRenderingInfoCustomSkylightEnvironment;
    case CRhRdkEventWatcher::ri_gamma_linear_workflow:
        return RasmRhinoRenderingInfoGammaLinearWorkflow;
    case CRhRdkEventWatcher::ri_post_effects:
        return RasmRhinoRenderingInfoPostEffects;
    case CRhRdkEventWatcher::ri_save_support_files:
    case CRhRdkEventWatcher::ri_gamma:
    case CRhRdkEventWatcher::ri_use_linear_workflow:
    case CRhRdkEventWatcher::ri_tone_mapping:
    case CRhRdkEventWatcher::ri_tone_mapper_params:
    case CRhRdkEventWatcher::ri_force32bit:
        break;
    }
    return std::nullopt;
}

auto layer_deletion_of(RasmRhinoLayerDeletion answer) -> std::optional<RasmRhinoLayerDeletion> {
    switch (answer) {
    case RasmRhinoLayerDeletionNone:
    case RasmRhinoLayerDeletionAll:
    case RasmRhinoLayerDeletionListed:
        return answer;
    }
    return std::nullopt;
}

auto layer_deletion_code(RasmRhinoLayerDeletion deletion) -> int {
    switch (deletion) {
    case RasmRhinoLayerDeletionNone:
        return 0;
    case RasmRhinoLayerDeletionAll:
        return 1;
    case RasmRhinoLayerDeletionListed:
        return 2;
    }
    std::unreachable();
}

auto combine(RasmRhinoLayerDeletion held, RasmRhinoLayerDeletion answer) -> RasmRhinoLayerDeletion {
    switch (answer) {
    case RasmRhinoLayerDeletionNone:
    case RasmRhinoLayerDeletionListed:
        return answer;
    case RasmRhinoLayerDeletionAll:
        return held;
    }
    std::unreachable();
}

auto identity_of(const CRhinoObject& object) -> RasmRhinoObject { return {.document = object.DocumentRuntimeSerialNumber(), .id = std::bit_cast<RasmRhinoUuid>(object.ModelObjectId())}; }

auto content_of(const CRhRdkContent& content) -> RasmRhinoContent {
    return {.document = CRhinoDoc::RuntimeSerialNumber(content.DocumentAssoc()), .id = std::bit_cast<RasmRhinoUuid>(content.InstanceId())};
}

}

// --- [REGISTRATIONS]

class Registration {
public:
    Registration(RasmRhinoEventKind kind, RasmRhinoHeadless headless, RasmRhinoEventWatcherCallbacks callbacks) noexcept
        : kind_{kind}, headless_{headless}, callbacks_{callbacks} {}

    Registration(const Registration&) = delete("released runs once for the context a registration took");
    Registration(Registration&&) = delete("released runs once for the context a registration took");
    auto operator=(const Registration&) -> Registration& = delete("released runs once for the context a registration took");
    auto operator=(Registration&&) -> Registration& = delete("released runs once for the context a registration took");

    ~Registration() { callbacks_.released(callbacks_.context); }

    auto watches(RasmRhinoEventKind kind, RasmRhinoHeadless headless) const noexcept -> bool { return kind_ == kind && headless_ == headless; }

    auto deliver(const RasmRhinoEvent& event) const -> void { callbacks_.on(callbacks_.context, &event); }

    auto answer(std::uint32_t document, ON_SimpleArray<int>& layer_index_list, RasmRhinoPrompt prompt) const -> std::optional<RasmRhinoLayerDeletion> {
        RasmRhinoLayerDeletion deletion = RasmRhinoLayerDeletionAll;
        const RasmRhinoEvent event{
            .kind = RasmRhinoEventKindDeleteLayerCheck,
            .input = {.delete_layer_check = {.layer_index_list = layer_index_list.Array(), .count = layer_index_list.UnsignedCount(), .answer = &deletion, .document = document, .prompt = prompt}},
        };
        return callbacks_.on(callbacks_.context, &event) == RasmRhinoStatusDone ? layer_deletion_of(deletion) : std::nullopt;
    }

private:
    RasmRhinoEventKind kind_;
    RasmRhinoHeadless headless_;
    RasmRhinoEventWatcherCallbacks callbacks_;
};

auto Registrations::add(RasmRhinoEventKind kind, RasmRhinoHeadless headless, RasmRhinoEventWatcherCallbacks callbacks) -> std::expected<RasmRhinoHandle, Refusal> {
    const std::scoped_lock lock{mutex_};
    return pool_.add([kind, headless, callbacks](RasmRhinoHandle) { return std::make_shared<const Registration>(kind, headless, callbacks); });
}

auto Registrations::remove(RasmRhinoHandle handle) -> std::expected<void, Refusal> {
    const auto removed = [this, handle] {
        const std::scoped_lock lock{mutex_};
        const auto found = pool_.find(handle).transform([](std::reference_wrapper<std::shared_ptr<const Registration>> held) { return held.get(); });
        return pool_.remove(handle).and_then([&found] { return found; });
    }();
    return removed.transform([](const std::shared_ptr<const Registration>&) {});
}

auto Registrations::clear() -> void {
    const auto vacated = [this] {
        const std::scoped_lock lock{mutex_};
        return std::exchange(pool_, {});
    }();
}

auto Registrations::find(RasmRhinoHandle handle) -> std::expected<std::shared_ptr<const Registration>, Refusal> {
    const std::scoped_lock lock{mutex_};
    return pool_.find(handle).transform([](std::reference_wrapper<std::shared_ptr<const Registration>> held) { return held.get(); });
}

auto Registrations::select(RasmRhinoEventKind kind, RasmRhinoHeadless headless) -> std::vector<RasmRhinoHandle> {
    const std::scoped_lock lock{mutex_};
    return pool_.entries() | std::views::filter([kind, headless](const auto& entry) { return entry.value.get()->watches(kind, headless); })
           | std::views::transform(&Pool<std::shared_ptr<const Registration>>::Entry::handle) | std::ranges::to<std::vector>();
}

// --- [DELIVERY]

namespace {

auto notify(const std::weak_ptr<Registrations>& registrations, RasmRhinoHeadless headless, const RasmRhinoEvent& event) -> void {
    if (const std::shared_ptr<Registrations> held = registrations.lock()) {
        for (const RasmRhinoHandle handle : held->select(event.kind, headless)) {
            if (const auto registration = held->find(handle)) {
                (*registration)->deliver(event);
            }
        }
    }
}

auto decide_layer_deletion(Registrations& registrations, RasmRhinoHeadless headless, std::uint32_t document, ON_SimpleArray<int>& layer_index_list, RasmRhinoPrompt prompt) -> RasmRhinoLayerDeletion {
    return std::ranges::fold_left(registrations.select(RasmRhinoEventKindDeleteLayerCheck, headless), RasmRhinoLayerDeletionAll, [&](RasmRhinoLayerDeletion held, RasmRhinoHandle handle) {
        return held == RasmRhinoLayerDeletionNone
                   ? held
                   : combine(held,
                             registrations.find(handle)
                                 .transform([&](const std::shared_ptr<const Registration>& registration) { return registration->answer(document, layer_index_list, prompt); })
                                 .value_or(std::nullopt)
                                 .value_or(RasmRhinoLayerDeletionAll));
    });
}

}

// --- [WATCHERS]

class DefinedEventWatcher final : public CRhinoEventWatcher {
public:
    DefinedEventWatcher(std::weak_ptr<Registrations> registrations, RasmRhinoHeadless headless, Headless aware)
        : CRhinoEventWatcher{aware.documents, aware.application}, registrations_{std::move(registrations)}, headless_{headless} {
        Register();
        Enable();
    }

    DefinedEventWatcher(const DefinedEventWatcher&) = delete("Rhino calls a watcher at the address it registered");
    DefinedEventWatcher(DefinedEventWatcher&&) = delete("Rhino calls a watcher at the address it registered");
    auto operator=(const DefinedEventWatcher&) -> DefinedEventWatcher& = delete("Rhino calls a watcher at the address it registered");
    auto operator=(DefinedEventWatcher&&) -> DefinedEventWatcher& = delete("Rhino calls a watcher at the address it registered");

    ~DefinedEventWatcher() override { UnRegister(); }

    auto is_registered() const -> bool { return IsEnabled(); }

    void OnUpdateObjectMesh(CRhinoDoc&, CRhinoObject& object, ON::mesh_type mesh_type) override {
        if (const auto type = mesh_type_of(mesh_type)) {
            notify(registrations_, headless_, {.kind = RasmRhinoEventKindUpdateObjectMesh, .input = {.update_object_mesh = {.object = identity_of(object), .mesh_type = *type}}});
        }
    }

    auto DeleteLayerCheck(CRhinoDoc& doc, ON_SimpleArray<int>& layer_index_list, bool quiet) -> int override {
        const std::shared_ptr<Registrations> held = registrations_.lock();
        return layer_deletion_code(held ? decide_layer_deletion(*held, headless_, doc.RuntimeSerialNumber(), layer_index_list, quiet ? RasmRhinoPromptQuiet : RasmRhinoPromptAllowed)
                                        : RasmRhinoLayerDeletionAll);
    }

    void AliasTableEvent(alias_event event, const CRhinoAppAliasList&, int alias_index, const CRhinoCommandAlias* old_settings) override {
        if (const auto changed = alias_event_of(event)) {
            notify(registrations_,
                   headless_,
                   {.kind = RasmRhinoEventKindAliasTable,
                    .input = {.alias_table = {.old_alias = old_settings == nullptr ? nullptr : &old_settings->m_alias,
                                              .old_macro = old_settings == nullptr ? nullptr : &old_settings->m_macro,
                                              .event = *changed,
                                              .alias_index = alias_index}}});
        }
    }

private:
    std::weak_ptr<Registrations> registrations_;
    RasmRhinoHeadless headless_;
};

class DefinedRdkEventWatcher final : public CRhRdkEventWatcher {
public:
    explicit DefinedRdkEventWatcher(std::weak_ptr<Registrations> registrations)
        : CRhRdkEventWatcher{false}, registrations_{std::move(registrations)} {
        Enable(true);
    }

    DefinedRdkEventWatcher(const DefinedRdkEventWatcher&) = delete("Rhino calls a watcher at the address it registered");
    DefinedRdkEventWatcher(DefinedRdkEventWatcher&&) = delete("Rhino calls a watcher at the address it registered");
    auto operator=(const DefinedRdkEventWatcher&) -> DefinedRdkEventWatcher& = delete("Rhino calls a watcher at the address it registered");
    auto operator=(DefinedRdkEventWatcher&&) -> DefinedRdkEventWatcher& = delete("Rhino calls a watcher at the address it registered");

    ~DefinedRdkEventWatcher() override { Enable(false); }

    auto is_registered() const -> bool { return IsEnabled(); }

    void OnRenderingSettingsChanged(const CRhRdkDocument& document, rendering_info info, const void*) override {
        if (const auto changed = rendering_info_of(info)) {
            notify(registrations_,
                   RasmRhinoHeadlessNone,
                   {.kind = RasmRhinoEventKindRenderingSettingsChanged, .input = {.rendering_settings = {.document = document.RhinoDocSerial(), .info = *changed}}});
        }
    }

    void OnPostEffectSettingsChanged(const CRhRdkDocument& document, const void*) override {
        notify(registrations_, RasmRhinoHeadlessNone, {.kind = RasmRhinoEventKindPostEffectSettingsChanged, .input = {.document = document.RhinoDocSerial()}});
    }

    void OnDisplayUpdateBegin() override { notify(registrations_, RasmRhinoHeadlessNone, {.kind = RasmRhinoEventKindDisplayUpdateBegin, .input = {}}); }

    void OnDisplayUpdateEnded() override { notify(registrations_, RasmRhinoHeadlessNone, {.kind = RasmRhinoEventKindDisplayUpdateEnded, .input = {}}); }

    void OnContentNotesChanging(const CRhRdkContent& content) override {
        notify(registrations_, RasmRhinoHeadlessNone, {.kind = RasmRhinoEventKindContentNotesChanging, .input = {.content = content_of(content)}});
    }

    void OnContentNotesChanged(const CRhRdkContent& content) override {
        notify(registrations_, RasmRhinoHeadlessNone, {.kind = RasmRhinoEventKindContentNotesChanged, .input = {.content = content_of(content)}});
    }

    void OnContentTagsChanging(const CRhRdkContent& content) override {
        notify(registrations_, RasmRhinoHeadlessNone, {.kind = RasmRhinoEventKindContentTagsChanging, .input = {.content = content_of(content)}});
    }

    void OnContentTagsChanged(const CRhRdkContent& content) override {
        notify(registrations_, RasmRhinoHeadlessNone, {.kind = RasmRhinoEventKindContentTagsChanged, .input = {.content = content_of(content)}});
    }

    void OnRenderingFinished(const IRhRdkRenderSession& session, bool success) override {
        notify(registrations_,
               RasmRhinoHeadlessNone,
               {.kind = RasmRhinoEventKindRenderingFinished,
                .input = {.rendering_finished = {.render_session = std::bit_cast<RasmRhinoUuid>(session.RenderSessionId()),
                                                 .document = session.RhinoDocSerialNumber(),
                                                 .result = success ? RasmRhinoRenderResultCompleted : RasmRhinoRenderResultFailed}}});
    }

    void OnRenderEngineStateChanged(bool busy) override {
        notify(registrations_,
               RasmRhinoHeadlessNone,
               {.kind = RasmRhinoEventKindRenderEngineStateChanged, .input = {.render_engine_state = busy ? RasmRhinoRenderEngineStateBusy : RasmRhinoRenderEngineStateIdle}});
    }

    void OnModifyObjectTextureMapping(const CRhRdkDocument&, const CRhinoObject& object) override {
        notify(registrations_, RasmRhinoHeadlessNone, {.kind = RasmRhinoEventKindModifyObjectTextureMapping, .input = {.object = identity_of(object)}});
    }

    void OnDecalAdded(const CRhinoObject& object, const IRhRdkDecal& decal) override {
        notify(registrations_,
               RasmRhinoHeadlessNone,
               {.kind = RasmRhinoEventKindDecalAdded, .input = {.decal = {.object = identity_of(object), .decal_crc = decal.CRC(), .old_decal_crc = RDK_NIL_DECAL_CRC}}});
    }

    void OnDecalDeleted(const CRhinoObject& object, RDK_DECAL_CRC old_decal_crc) override {
        notify(registrations_,
               RasmRhinoHeadlessNone,
               {.kind = RasmRhinoEventKindDecalDeleted, .input = {.decal = {.object = identity_of(object), .decal_crc = RDK_NIL_DECAL_CRC, .old_decal_crc = old_decal_crc}}});
    }

    void OnDecalModified(const CRhinoObject& object, const IRhRdkDecal& decal, RDK_DECAL_CRC old_decal_crc) override {
        notify(registrations_,
               RasmRhinoHeadlessNone,
               {.kind = RasmRhinoEventKindDecalModified, .input = {.decal = {.object = identity_of(object), .decal_crc = decal.CRC(), .old_decal_crc = old_decal_crc}}});
    }

private:
    std::weak_ptr<Registrations> registrations_;
};

class DefinedDisplayModeSettingsWatcher final : public CRhinoDisplayModeSettingsChanged {
public:
    DefinedDisplayModeSettingsWatcher(std::weak_ptr<Registrations> registrations, RasmRhinoHeadless headless, Headless aware, const ON_UUID& product)
        : CRhinoDisplayModeSettingsChanged{product, aware.documents, aware.application}, registrations_{std::move(registrations)}, headless_{headless} {
        Register();
    }

    DefinedDisplayModeSettingsWatcher(const DefinedDisplayModeSettingsWatcher&) = delete("Rhino calls a watcher at the address it registered");
    DefinedDisplayModeSettingsWatcher(DefinedDisplayModeSettingsWatcher&&) = delete("Rhino calls a watcher at the address it registered");
    auto operator=(const DefinedDisplayModeSettingsWatcher&) -> DefinedDisplayModeSettingsWatcher& = delete("Rhino calls a watcher at the address it registered");
    auto operator=(DefinedDisplayModeSettingsWatcher&&) -> DefinedDisplayModeSettingsWatcher& = delete("Rhino calls a watcher at the address it registered");

    ~DefinedDisplayModeSettingsWatcher() override { Unregister(); }

    auto is_registered() const -> bool { return IsRegistered(); }

    void Notify(const CParameters& params) override {
        notify(registrations_, headless_, {.kind = RasmRhinoEventKindDisplayModeSettingsChanged, .input = {.display_mode = std::bit_cast<RasmRhinoUuid>(params.m_changed_display_mode_id)}});
    }

private:
    std::weak_ptr<Registrations> registrations_;
    RasmRhinoHeadless headless_;
};

class DefinedBeforePostReadViewWatcher final : public CRhinoOnBeforePostReadViewUpdate {
public:
    DefinedBeforePostReadViewWatcher(std::weak_ptr<Registrations> registrations, RasmRhinoHeadless headless, Headless aware, const ON_UUID& product)
        : CRhinoOnBeforePostReadViewUpdate{product, aware.documents, aware.application}, registrations_{std::move(registrations)}, headless_{headless} {
        Register();
    }

    DefinedBeforePostReadViewWatcher(const DefinedBeforePostReadViewWatcher&) = delete("Rhino calls a watcher at the address it registered");
    DefinedBeforePostReadViewWatcher(DefinedBeforePostReadViewWatcher&&) = delete("Rhino calls a watcher at the address it registered");
    auto operator=(const DefinedBeforePostReadViewWatcher&) -> DefinedBeforePostReadViewWatcher& = delete("Rhino calls a watcher at the address it registered");
    auto operator=(DefinedBeforePostReadViewWatcher&&) -> DefinedBeforePostReadViewWatcher& = delete("Rhino calls a watcher at the address it registered");

    ~DefinedBeforePostReadViewWatcher() override { Unregister(); }

    auto is_registered() const -> bool { return IsRegistered(); }

    void Notify(const CParameters& params) override {
        if (params.m_fro != nullptr) {
            notify(registrations_,
                   headless_,
                   {.kind = RasmRhinoEventKindBeforePostReadViewUpdate,
                    .input = {.post_read_view_update = {.document = params.m_fro->DestinationDocumentSerialNumber(), .read = params.m_fro->Merge() ? RasmRhinoFileReadMerge : RasmRhinoFileReadOpen}}});
        }
    }

private:
    std::weak_ptr<Registrations> registrations_;
    RasmRhinoHeadless headless_;
};

namespace {

template <typename Defined>
    requires std::constructible_from<DefinedWatcher, std::unique_ptr<Defined>>
auto confirm(std::unique_ptr<Defined> defined) -> std::expected<DefinedWatcher, Refusal> {
    return defined->is_registered() ? std::expected<DefinedWatcher, Refusal>{std::move(defined)} : std::unexpected{Refusal::Declined};
}

auto define(const Watch& watch, Headless aware, const ON_UUID& product, const std::weak_ptr<Registrations>& registrations) -> std::expected<DefinedWatcher, Refusal> {
    switch (watch.watcher) {
    case Watcher::EventWatcher:
        return confirm(std::make_unique<DefinedEventWatcher>(registrations, watch.headless, aware));
    case Watcher::RdkEventWatcher:
        return confirm(std::make_unique<DefinedRdkEventWatcher>(registrations));
    case Watcher::DisplayModeSettingsChanged:
        return confirm(std::make_unique<DefinedDisplayModeSettingsWatcher>(registrations, watch.headless, aware, product));
    case Watcher::OnBeforePostReadViewUpdate:
        return confirm(std::make_unique<DefinedBeforePostReadViewWatcher>(registrations, watch.headless, aware, product));
    }
    std::unreachable();
}

}

// --- [MAIN_LOOP]

class ContinuousMainLoop {
    struct Enabled {};

public:
    explicit ContinuousMainLoop(Enabled) noexcept {}

    ContinuousMainLoop(const ContinuousMainLoop&) = delete("one owner disables the loop its enable started");
    ContinuousMainLoop(ContinuousMainLoop&&) = delete("one owner disables the loop its enable started");
    auto operator=(const ContinuousMainLoop&) -> ContinuousMainLoop& = delete("one owner disables the loop its enable started");
    auto operator=(ContinuousMainLoop&&) -> ContinuousMainLoop& = delete("one owner disables the loop its enable started");

    ~ContinuousMainLoop() { ::RhinoDisableContinuousMainLoop(); }

    static auto enable() -> std::expected<std::shared_ptr<const ContinuousMainLoop>, Refusal> {
        return ::RhinoEnableContinuousMainLoop() ? std::expected<std::shared_ptr<const ContinuousMainLoop>, Refusal>{std::make_shared<const ContinuousMainLoop>(Enabled{})}
                                                 : std::unexpected{Refusal::Declined};
    }
};

// --- [STATE]

State::State(const ON_UUID& product)
    : product_{product}, registrations_{std::make_shared<Registrations>()} {}

State::~State() { registrations_->clear(); }

auto State::register_watcher(RasmRhinoEventKind kind, RasmRhinoHeadless headless, RasmRhinoEventWatcherCallbacks callbacks) -> std::expected<RasmRhinoHandle, Refusal> {
    return watch_of(kind, headless).and_then([this](const Watch& watch) { return start(watch); }).and_then([this, kind, headless, callbacks] {
        return registrations_->add(kind, headless, callbacks);
    });
}

auto State::unregister_watcher(RasmRhinoHandle watcher) -> std::expected<void, Refusal> { return registrations_->remove(watcher); }

auto State::enable_continuous_main_loop() -> std::expected<RasmRhinoHandle, Refusal> {
    const std::shared_ptr<const ContinuousMainLoop> current = continuous_.lock();
    return (current ? std::expected<std::shared_ptr<const ContinuousMainLoop>, Refusal>{current} : ContinuousMainLoop::enable())
        .and_then([this](const std::shared_ptr<const ContinuousMainLoop>& loop) {
            return loops_.add([&loop](RasmRhinoHandle) { return loop; }).transform([this, &loop](RasmRhinoHandle handle) {
                continuous_ = loop;
                return handle;
            });
        });
}

auto State::disable_continuous_main_loop(RasmRhinoHandle loop) -> std::expected<void, Refusal> { return loops_.remove(loop); }

auto State::start(const Watch& watch) -> std::expected<void, Refusal> {
    return watchers_.contains(watch)
               ? std::expected<void, Refusal>{}
               : headless_of(watch.headless).and_then([this, &watch](Headless aware) { return define(watch, aware, product_, registrations_); }).transform([this, &watch](DefinedWatcher watcher) {
                     watchers_.emplace(watch, std::move(watcher));
                 });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

RasmRhinoStatus rasm_rhino_events_watcher_register(
    RasmRhinoSession* _Nonnull session, RasmRhinoEventKind kind, RasmRhinoHeadless headless, RasmRhinoEventWatcherCallbacks callbacks, RasmRhinoEventWatcherHandle* _Nonnull watcher) noexcept {
    return rasm::rhino::status_of(session->events->register_watcher(kind, headless, callbacks).transform([](RasmRhinoHandle handle) { return RasmRhinoEventWatcherHandle{.handle = handle}; }),
                                  *watcher);
}

RasmRhinoStatus rasm_rhino_events_watcher_unregister(RasmRhinoSession* _Nonnull session, RasmRhinoEventWatcherHandle watcher) noexcept {
    return rasm::rhino::status_of(session->events->unregister_watcher(watcher.handle));
}

RasmRhinoStatus rasm_rhino_events_continuous_main_loop_enable(RasmRhinoSession* _Nonnull session, RasmRhinoContinuousMainLoopHandle* _Nonnull loop) noexcept {
    return rasm::rhino::status_of(session->events->enable_continuous_main_loop().transform([](RasmRhinoHandle handle) { return RasmRhinoContinuousMainLoopHandle{.handle = handle}; }), *loop);
}

RasmRhinoStatus rasm_rhino_events_continuous_main_loop_disable(RasmRhinoSession* _Nonnull session, RasmRhinoContinuousMainLoopHandle loop) noexcept {
    return rasm::rhino::status_of(session->events->disable_continuous_main_loop(loop.handle));
}
