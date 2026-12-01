#include <dispatch/dispatch.h>

#include <array>
#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <utility>
#include <variant>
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

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(std::cmp_equal(std::to_underlying(RasmRhinoMeshTypeDefault), std::to_underlying(ON::default_mesh))
              && std::cmp_equal(std::to_underlying(RasmRhinoMeshTypeRender), std::to_underlying(ON::render_mesh))
              && std::cmp_equal(std::to_underlying(RasmRhinoMeshTypeAnalysis), std::to_underlying(ON::analysis_mesh))
              && std::cmp_equal(std::to_underlying(RasmRhinoMeshTypePreview), std::to_underlying(ON::preview_mesh))
              && std::cmp_equal(std::to_underlying(RasmRhinoMeshTypeAny), std::to_underlying(ON::any_mesh)));
static_assert(std::cmp_equal(std::to_underlying(RasmRhinoAliasEventAdded), std::to_underlying(CRhinoEventWatcher::alias_added))
              && std::cmp_equal(std::to_underlying(RasmRhinoAliasEventDeleted), std::to_underlying(CRhinoEventWatcher::alias_deleted))
              && std::cmp_equal(std::to_underlying(RasmRhinoAliasEventUndeleted), std::to_underlying(CRhinoEventWatcher::alias_undeleted))
              && std::cmp_equal(std::to_underlying(RasmRhinoAliasEventModified), std::to_underlying(CRhinoEventWatcher::alias_modified))
              && std::cmp_equal(std::to_underlying(RasmRhinoAliasEventSorted), std::to_underlying(CRhinoEventWatcher::alias_sorted))
              && std::cmp_equal(std::to_underlying(RasmRhinoAliasEventCurrent), std::to_underlying(CRhinoEventWatcher::alias_current)));
static_assert(std::cmp_equal(std::to_underlying(RasmRhinoRenderingInfoDithering), std::to_underlying(CRhRdkEventWatcher::ri_dithering))
              && std::cmp_equal(std::to_underlying(RasmRhinoRenderingInfoCustomReflectiveEnvironment), std::to_underlying(CRhRdkEventWatcher::ri_custom_reflective_env))
              && std::cmp_equal(std::to_underlying(RasmRhinoRenderingInfoRhinoSettings), std::to_underlying(CRhRdkEventWatcher::ri_rhino_settings))
              && std::cmp_equal(std::to_underlying(RasmRhinoRenderingInfoRenderChannels), std::to_underlying(CRhRdkEventWatcher::ri_render_channels))
              && std::cmp_equal(std::to_underlying(RasmRhinoRenderingInfoSafeFrame), std::to_underlying(CRhRdkEventWatcher::ri_safe_frame))
              && std::cmp_equal(std::to_underlying(RasmRhinoRenderingInfoGroundPlane), std::to_underlying(CRhRdkEventWatcher::ri_ground_plane))
              && std::cmp_equal(std::to_underlying(RasmRhinoRenderingInfoSkylight), std::to_underlying(CRhRdkEventWatcher::ri_skylight))
              && std::cmp_equal(std::to_underlying(RasmRhinoRenderingInfoSun), std::to_underlying(CRhRdkEventWatcher::ri_sun))
              && std::cmp_equal(std::to_underlying(RasmRhinoRenderingInfoBackgroundEnvironment), std::to_underlying(CRhRdkEventWatcher::ri_background_env))
              && std::cmp_equal(std::to_underlying(RasmRhinoRenderingInfoCustomSkylightEnvironment), std::to_underlying(CRhRdkEventWatcher::ri_custom_skylight_env))
              && std::cmp_equal(std::to_underlying(RasmRhinoRenderingInfoGammaLinearWorkflow), std::to_underlying(CRhRdkEventWatcher::ri_gamma_linear_workflow))
              && std::cmp_equal(std::to_underlying(RasmRhinoRenderingInfoPostEffects), std::to_underlying(CRhRdkEventWatcher::ri_post_effects)));

// --- [SERVICES] ------------------------------------------------------------------------

// --- [SUBSCRIPTIONS]

auto Subscriptions::add(const Watch& watch, RasmRhinoEventWatcherCallbacks callbacks) -> std::expected<RasmRhinoHandle, Refusal> {
    const std::scoped_lock lock{mutex_};
    return pool_.add([&watch, callbacks](RasmRhinoHandle) { return Subscription{.registration = Registration{callbacks}, .watch = watch}; });
}

auto Subscriptions::remove(RasmRhinoHandle handle) -> std::expected<Subscription, Refusal> {
    const std::scoped_lock lock{mutex_};
    std::expected<Subscription, Refusal> removed = pool_.find(handle).transform([](Subscription& held) { return std::move(held); });
    static_cast<void>(pool_.remove(handle));
    return removed;
}

auto Subscriptions::clear() -> void {
    const auto vacated = [this] {
        const std::scoped_lock lock{mutex_};
        return std::exchange(pool_, {});
    }();
}

auto Subscriptions::callbacks(RasmRhinoHandle handle) -> std::optional<Registration<RasmRhinoEventWatcherCallbacks>> {
    const std::scoped_lock lock{mutex_};
    return registration_of(pool_, handle, &Subscription::registration);
}

auto Subscriptions::select(const Watch& watch) -> std::vector<RasmRhinoHandle> {
    const std::scoped_lock lock{mutex_};
    return pool_.entries() | std::views::filter([&watch](const auto& entry) { return entry.value.get().watch == watch; }) | std::views::transform(&Pool<Subscription>::Entry::handle)
           | std::ranges::to<std::vector>();
}

// --- [DELIVERY]

namespace {

auto layer_deletion_of(RasmRhinoLayerDeletion deletion) -> std::optional<RasmRhinoLayerDeletion> {
    switch (deletion) {
    case RasmRhinoLayerDeletionNone:
    case RasmRhinoLayerDeletionAll:
    case RasmRhinoLayerDeletionListed:
        return deletion;
    }
    return std::nullopt;
}

auto answer_of(const std::weak_ptr<Subscriptions>& subscriptions, RasmRhinoHandle handle, std::uint32_t document, ON_SimpleArray<int>& layer_index_list, RasmRhinoPrompt prompt)
    -> RasmRhinoLayerDeletion {
    ON_SimpleArray<int> staged{layer_index_list};
    RasmRhinoEventAnswer answer{.layer_index_list = staged.Array(), .layer_deletion = RasmRhinoLayerDeletionAll};
    const RasmRhinoEvent event{
        .input = {.delete_layer_check = {.layer_index_list = layer_index_list.Array(), .count = layer_index_list.UnsignedCount(), .document = document, .prompt = prompt}},
        .answer = &answer,
        .kind = RasmRhinoEventKindDeleteLayerCheck,
    };
    const std::optional<RasmRhinoLayerDeletion> deletion =
        ask(subscriptions, &Subscriptions::callbacks, handle, event) == RasmRhinoStatusDone ? layer_deletion_of(answer.layer_deletion) : std::nullopt;
    if (deletion == RasmRhinoLayerDeletionListed) {
        layer_index_list = std::move(staged);
    }
    return deletion.value_or(RasmRhinoLayerDeletionAll);
}

template <typename Base>
class Watching : public Base {
public:
    template <typename... Arguments>
    Watching(std::weak_ptr<Subscriptions> subscriptions, const Watch& watch, Arguments... arguments)
        : Base{arguments...}, subscriptions_{std::move(subscriptions)}, watch_{watch} {}

    Watching(const Watching&) = delete("Rhino calls a watcher at the address it registered");
    Watching(Watching&&) = delete("Rhino calls a watcher at the address it registered");
    auto operator=(const Watching&) -> Watching& = delete("Rhino calls a watcher at the address it registered");
    auto operator=(Watching&&) -> Watching& = delete("Rhino calls a watcher at the address it registered");

    ~Watching() override = default;

    auto serve(const std::weak_ptr<Subscriptions>& subscriptions) -> void { subscriptions_ = subscriptions; }

protected:
    auto emit(RasmRhinoEventKind kind, const RasmRhinoEventInput& input, std::shared_ptr<const void> read = nullptr) const -> void {
        if (kind != watch_.kind) {
            return;
        }
        if (::RhinoIsMainThread()) {
            deliver(input);
            return;
        }
        dispatch_async_f(dispatch_get_main_queue(), std::make_unique<Delivery>(Delivery{.watcher = *this, .input = input, .read = std::move(read)}).release(), [](void* context) {
            const std::unique_ptr<Delivery> delivery{static_cast<Delivery*>(context)};
            delivery->watcher.get().deliver(delivery->input);
        });
    }

    auto decide_layer_deletion(std::uint32_t document, ON_SimpleArray<int>& layer_index_list, RasmRhinoPrompt prompt) const -> std::optional<RasmRhinoLayerDeletion> {
        if (watch_.kind != RasmRhinoEventKindDeleteLayerCheck || !::RhinoIsMainThread()) {
            return std::nullopt;
        }
        const std::weak_ptr<Subscriptions> subscriptions = subscriptions_;
        const std::shared_ptr<Subscriptions> held = subscriptions.lock();
        RasmRhinoLayerDeletion decided = RasmRhinoLayerDeletionAll;
        for (const RasmRhinoHandle handle : held == nullptr ? std::vector<RasmRhinoHandle>{} : held->select(watch_)) {
            if (decided == RasmRhinoLayerDeletionNone) {
                break;
            }
            const RasmRhinoLayerDeletion answered = answer_of(subscriptions, handle, document, layer_index_list, prompt);
            decided = answered == RasmRhinoLayerDeletionAll ? decided : answered;
        }
        return decided;
    }

private:
    struct Delivery {
        std::reference_wrapper<const Watching> watcher;
        RasmRhinoEventInput input;
        std::shared_ptr<const void> read;
    };

    auto deliver(const RasmRhinoEventInput& input) const -> void {
        const std::weak_ptr<Subscriptions> subscriptions = subscriptions_;
        const std::shared_ptr<Subscriptions> held = subscriptions.lock();
        RasmRhinoEventAnswer unread{.layer_index_list = nullptr, .layer_deletion = RasmRhinoLayerDeletionAll};
        const RasmRhinoEvent event{.input = input, .answer = &unread, .kind = watch_.kind};
        for (const RasmRhinoHandle handle : held == nullptr ? std::vector<RasmRhinoHandle>{} : held->select(watch_)) {
            static_cast<void>(ask(subscriptions, &Subscriptions::callbacks, handle, event));
        }
    }

    std::weak_ptr<Subscriptions> subscriptions_;
    Watch watch_;
};

}

// --- [WATCHERS]

namespace {

struct OldAlias {
    ON_wString alias;
    ON_wString macro;
};

auto content_of(const CRhRdkContent& content) -> RasmRhinoContent {
    return {.document = CRhinoDoc::RuntimeSerialNumber(content.DocumentAssoc()), .id = std::bit_cast<RasmRhinoUuid>(content.InstanceId())};
}

auto rendering_info_of(CRhRdkEventWatcher::rendering_info info) -> std::optional<RasmRhinoRenderingInfo> {
    switch (info) {
    case CRhRdkEventWatcher::ri_dithering:
    case CRhRdkEventWatcher::ri_custom_reflective_env:
    case CRhRdkEventWatcher::ri_rhino_settings:
    case CRhRdkEventWatcher::ri_render_channels:
    case CRhRdkEventWatcher::ri_safe_frame:
    case CRhRdkEventWatcher::ri_ground_plane:
    case CRhRdkEventWatcher::ri_skylight:
    case CRhRdkEventWatcher::ri_sun:
    case CRhRdkEventWatcher::ri_background_env:
    case CRhRdkEventWatcher::ri_custom_skylight_env:
    case CRhRdkEventWatcher::ri_gamma_linear_workflow:
    case CRhRdkEventWatcher::ri_post_effects:
        return static_cast<RasmRhinoRenderingInfo>(info);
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

}

class DefinedEventWatcher final : public Watching<CRhinoEventWatcher> {
public:
    using Watching::Watching;

    void OnUpdateObjectMesh(CRhinoDoc&, CRhinoObject& object, ON::mesh_type mesh_type) override {
        emit(RasmRhinoEventKindUpdateObjectMesh, {.update_object_mesh = {.object = identity_of(object), .mesh_type = static_cast<RasmRhinoMeshType>(mesh_type)}});
    }

    auto DeleteLayerCheck(CRhinoDoc& doc, ON_SimpleArray<int>& layer_index_list, bool quiet) -> int override {
        const std::optional<RasmRhinoLayerDeletion> decided = decide_layer_deletion(doc.RuntimeSerialNumber(), layer_index_list, quiet ? RasmRhinoPromptQuiet : RasmRhinoPromptAllowed);
        return decided ? static_cast<int>(*decided) : CRhinoEventWatcher::DeleteLayerCheck(doc, layer_index_list, quiet);
    }

    void AliasTableEvent(alias_event event, const CRhinoAppAliasList&, int alias_index, const CRhinoCommandAlias* old_settings) override {
        const std::shared_ptr<const OldAlias> old = old_settings == nullptr ? nullptr : std::make_shared<const OldAlias>(OldAlias{.alias = old_settings->m_alias, .macro = old_settings->m_macro});
        const RasmRhinoAliasTable alias_table{
            .old_alias = old == nullptr ? nullptr : &old->alias,
            .old_macro = old == nullptr ? nullptr : &old->macro,
            .event = static_cast<RasmRhinoAliasEvent>(event),
            .alias_index = alias_index,
        };
        emit(RasmRhinoEventKindAliasTable, {.alias_table = alias_table}, old);
    }
};

class DefinedRdkEventWatcher final : public Watching<CRhRdkEventWatcher> {
public:
    using Watching::Watching;

    void OnRenderingSettingsChanged(const CRhRdkDocument& document, rendering_info info, const void*) override {
        if (const std::optional<RasmRhinoRenderingInfo> changed = rendering_info_of(info)) {
            emit(RasmRhinoEventKindRenderingSettingsChanged, {.rendering_settings = {.document = document.RhinoDocSerial(), .info = *changed}});
        }
    }

    void OnPostEffectSettingsChanged(const CRhRdkDocument& document, const void*) override { emit(RasmRhinoEventKindPostEffectSettingsChanged, {.document = document.RhinoDocSerial()}); }

    void OnDisplayUpdateBegin() override { emit(RasmRhinoEventKindDisplayUpdateBegin, {}); }

    void OnDisplayUpdateEnded() override { emit(RasmRhinoEventKindDisplayUpdateEnded, {}); }

    void OnContentNotesChanging(const CRhRdkContent& content) override { emit(RasmRhinoEventKindContentNotesChanging, {.content = content_of(content)}); }

    void OnContentNotesChanged(const CRhRdkContent& content) override { emit(RasmRhinoEventKindContentNotesChanged, {.content = content_of(content)}); }

    void OnContentTagsChanging(const CRhRdkContent& content) override { emit(RasmRhinoEventKindContentTagsChanging, {.content = content_of(content)}); }

    void OnContentTagsChanged(const CRhRdkContent& content) override { emit(RasmRhinoEventKindContentTagsChanged, {.content = content_of(content)}); }

    void OnRenderingFinished(const IRhRdkRenderSession& session, bool success) override {
        const RasmRhinoRenderingFinished rendering_finished{
            .render_session = std::bit_cast<RasmRhinoUuid>(session.RenderSessionId()),
            .document = session.RhinoDocSerialNumber(),
            .result = success ? RasmRhinoRenderResultCompleted : RasmRhinoRenderResultFailed,
        };
        emit(RasmRhinoEventKindRenderingFinished, {.rendering_finished = rendering_finished});
    }

    void OnRenderEngineStateChanged(bool busy) override {
        emit(RasmRhinoEventKindRenderEngineStateChanged, {.render_engine_state = busy ? RasmRhinoRenderEngineStateBusy : RasmRhinoRenderEngineStateIdle});
    }

    void OnModifyObjectTextureMapping(const CRhRdkDocument&, const CRhinoObject& object) override { emit(RasmRhinoEventKindModifyObjectTextureMapping, {.object = identity_of(object)}); }

    void OnDecalAdded(const CRhinoObject& object, const IRhRdkDecal& decal) override {
        emit(RasmRhinoEventKindDecalAdded, {.decal = {.object = identity_of(object), .decal_crc = decal.CRC(), .old_decal_crc = ON_NIL_DECAL_CRC}});
    }

    void OnDecalDeleted(const CRhinoObject& object, RDK_DECAL_CRC old_decal_crc) override {
        emit(RasmRhinoEventKindDecalDeleted, {.decal = {.object = identity_of(object), .decal_crc = ON_NIL_DECAL_CRC, .old_decal_crc = old_decal_crc}});
    }

    void OnDecalModified(const CRhinoObject& object, const IRhRdkDecal& decal, RDK_DECAL_CRC old_decal_crc) override {
        emit(RasmRhinoEventKindDecalModified, {.decal = {.object = identity_of(object), .decal_crc = decal.CRC(), .old_decal_crc = old_decal_crc}});
    }
};

class DefinedDisplayModeSettingsChanged final : public Watching<CRhinoDisplayModeSettingsChanged> {
public:
    using Watching::Watching;

    void Notify(const CParameters& params) override { emit(RasmRhinoEventKindDisplayModeSettingsChanged, {.display_mode = std::bit_cast<RasmRhinoUuid>(params.m_changed_display_mode_id)}); }
};

class DefinedOnBeforePostReadViewUpdate final : public Watching<CRhinoOnBeforePostReadViewUpdate> {
public:
    using Watching::Watching;

    void Notify(const CParameters& params) override {
        if (params.m_fro != nullptr) {
            const RasmRhinoPostReadViewUpdate update{.document = params.m_fro->DestinationDocumentSerialNumber(), .read = params.m_fro->Merge() ? RasmRhinoFileReadMerge : RasmRhinoFileReadOpen};
            emit(RasmRhinoEventKindBeforePostReadViewUpdate, {.post_read_view_update = update});
        }
    }
};

// --- [STATE]

namespace {

auto listen(CRhinoEventWatcher& watcher) -> bool {
    watcher.Register();
    watcher.Enable();
    return watcher.IsEnabled();
}

auto listen(CRhinoEventWatcherEx& watcher) -> bool { return watcher.Register(); }

auto listen(const CRhRdkEventWatcher& watcher) -> bool { return watcher.IsEnabled(); }

template <typename Defined>
    requires std::constructible_from<Watcher, std::reference_wrapper<Defined>>
auto start_watcher(std::unique_ptr<Defined> defined) -> std::expected<Watcher, Refusal> {
    return listen(*defined) ? std::expected<Watcher, Refusal>{std::ref(*defined.release())} : std::unexpected{Refusal::Declined};
}

auto enable(Watcher watcher, bool enabled) -> void {
    watcher.visit([enabled](auto defined) { defined.get().Enable(enabled); });
}

auto watcher_of(const Watch& watch, const std::weak_ptr<Subscriptions>& subscriptions) -> std::expected<Watcher, Refusal> {
    const auto product = std::bit_cast<ON_UUID>(watch.product);
    const bool documents = has_flag(watch.headless, RasmRhinoHeadlessFlagBitsDocuments);
    const bool application = has_flag(watch.headless, RasmRhinoHeadlessFlagBitsApplication);
    switch (watch.kind) {
    case RasmRhinoEventKindUpdateObjectMesh:
    case RasmRhinoEventKindDeleteLayerCheck:
    case RasmRhinoEventKindAliasTable:
        return start_watcher(std::make_unique<DefinedEventWatcher>(subscriptions, watch, documents, application));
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
        return watch.headless == 0U ? start_watcher(std::make_unique<DefinedRdkEventWatcher>(subscriptions, watch)) : std::unexpected{Refusal::Mismatched};
    case RasmRhinoEventKindDisplayModeSettingsChanged:
        return start_watcher(std::make_unique<DefinedDisplayModeSettingsChanged>(subscriptions, watch, product, documents, application));
    case RasmRhinoEventKindBeforePostReadViewUpdate:
        return start_watcher(std::make_unique<DefinedOnBeforePostReadViewUpdate>(subscriptions, watch, product, documents, application));
    }
    return std::unexpected{Refusal::Invalid};
}

}

State::State(const ON_UUID& product)
    : product_{std::bit_cast<std::array<std::uint8_t, sizeof(ON_UUID)>>(product)}, subscriptions_{std::make_shared<Subscriptions>()} {
    if (idle_ == nullptr) {
        idle_ = std::make_unique<std::flat_multimap<Watch, Watcher>>().release();
    }
}

State::~State() {
    for (const auto& [watch, watcher] : watchers_) {
        enable(watcher, false);
        idle_->emplace(watch, watcher);
    }
    subscriptions_->clear();
}

auto State::register_watcher(RasmRhinoEventKind kind, RasmRhinoHeadlessFlags headless, RasmRhinoEventWatcherCallbacks callbacks) -> std::expected<RasmRhinoHandle, Refusal> {
    return flag_set_of<RasmRhinoHeadlessFlagBitsDocuments, RasmRhinoHeadlessFlagBitsApplication>(headless).and_then([this, kind, callbacks](RasmRhinoHeadlessFlags flags) {
        const Watch watch{.product = product_, .kind = kind, .headless = flags};
        return start(watch).and_then([this, &watch, callbacks] {
            const std::expected<RasmRhinoHandle, Refusal> added = subscriptions_->add(watch, callbacks);
            reconcile(watch);
            return added;
        });
    });
}

auto State::unregister_watcher(RasmRhinoHandle watcher) -> std::expected<void, Refusal> {
    return subscriptions_->remove(watcher).transform([this](const Subscription& removed) { reconcile(removed.watch); });
}

auto State::start(const Watch& watch) -> std::expected<void, Refusal> {
    return watchers_.contains(watch) ? std::expected<void, Refusal>{} : claim(watch).transform([this, &watch](Watcher watcher) { watchers_.emplace(watch, watcher); });
}

auto State::claim(const Watch& watch) -> std::expected<Watcher, Refusal> {
    const auto found = idle_->find(watch);
    if (found == idle_->end()) {
        return watcher_of(watch, subscriptions_);
    }
    const Watcher watcher = found->second;
    idle_->erase(found);
    watcher.visit([this](auto defined) { defined.get().serve(subscriptions_); });
    return watcher;
}

auto State::reconcile(const Watch& watch) -> void { enable(watchers_.find(watch)->second, !subscriptions_->select(watch).empty()); }

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_events_watcher_register(
    RasmRhinoSession* _Nonnull session, RasmRhinoEventKind kind, RasmRhinoHeadlessFlags headless, RasmRhinoEventWatcherCallbacks callbacks, RasmRhinoEventWatcherHandle* _Nonnull watcher) noexcept {
    return status_of(session->events->register_watcher(kind, headless, callbacks).transform([](RasmRhinoHandle handle) { return RasmRhinoEventWatcherHandle{.handle = handle}; }), *watcher);
}

extern "C" RasmRhinoStatus rasm_rhino_events_watcher_unregister(RasmRhinoSession* _Nonnull session, RasmRhinoEventWatcherHandle watcher) noexcept {
    return status_of(session->events->unregister_watcher(watcher.handle));
}

extern "C" RasmRhinoStatus rasm_rhino_events_continuous_main_loop_enable() noexcept { return ::RhinoEnableContinuousMainLoop() ? RasmRhinoStatusDone : RasmRhinoStatusDeclined; }

extern "C" void rasm_rhino_events_continuous_main_loop_disable() noexcept { ::RhinoDisableContinuousMainLoop(); }

}
