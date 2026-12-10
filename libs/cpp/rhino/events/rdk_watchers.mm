#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <array>
#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "rhino/events/events.h"
#include "rhino/events/watcher.hpp"
#include "rhino/runtime/boundary.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::events {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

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

// --- [OPERATIONS] ----------------------------------------------------------------------

auto instances(const std::same_as<CRhRdkContentArray> auto&... contents) -> std::vector<rasm_rhino_uuid> {
    return std::array{std::span{contents}...}
           | std::views::join
           | std::views::transform([](const CRhRdkContent* content) { return std::bit_cast<rasm_rhino_uuid>(content->InstanceId()); })
           | std::ranges::to<std::vector>();
}

auto decal_event(const CRhinoObject& object, std::optional<const IRhRdkDecal&> decal = std::nullopt, RDK_DECAL_CRC previous = 0U) -> Event {
    return {.document = object.DocumentRuntimeSerialNumber(), .serial = object.RuntimeSerialNumber(), .value = decal.transform(&IRhRdkDecal::CRC).value_or(0U), .previous = previous};
}

auto content_event(std::optional<const CRhRdkContent&> content) -> Event {
    return content
        .transform([](const CRhRdkContent& held) -> Event { return {.id = std::bit_cast<rasm_rhino_uuid>(held.InstanceId()), .document = CRhinoDoc::RuntimeSerialNumber(held.DocumentAssoc())}; })
        .value_or(Event{});
}

auto filter_event(const CRhRdkDocument& rdk_document, const CRhRdkUuidCollection& excluded) -> Event {
    CRhRdkUuidCollection walked{excluded};
    walked.ResetIterator();
    Event event{.document = rdk_document.RhinoDocSerial()};
    for (UUID next{}; walked.Next(next);) {
        event.ids.push_back(std::bit_cast<rasm_rhino_uuid>(next));
    }
    return event;
}

// --- [SERVICES] ------------------------------------------------------------------------

class Rdk_event_watcher final : public Sdk_watcher<CRhRdkEventWatcher> {
public:
    Rdk_event_watcher(const Watch& watch, std::optional<ON_UUID> custom)
        : Sdk_watcher{watch, false}, custom_{custom} {}

    // --- [DOCUMENTS]

    auto OnLazyTimer() -> void override {
        deliver_guarded(rasm_rhino_event_kind_lazy_timer, [] { return Event{}; });
    }

    auto OnRenderingSettingsChanged(const CRhRdkDocument& rdk_document, rendering_info info, const void*) -> void override {
        deliver_guarded(rasm_rhino_event_kind_rendering_settings_changed, [&] {
            return rendering_infos.encode(info).transform(
                [&](rasm_rhino_rendering_info encoded) { return Event{.document = rdk_document.RhinoDocSerial(), .value = static_cast<std::uint32_t>(encoded)}; });
        });
    }

    auto OnRhinoSettingsChanged(const CRhRdkDocument& rdk_document) -> void override {
        deliver_guarded(rasm_rhino_event_kind_rhino_settings_changed, [&] { return Event{.document = rdk_document.RhinoDocSerial()}; });
    }

    auto OnDisplayUpdateBegin() -> void override {
        deliver_guarded(rasm_rhino_event_kind_display_update_begin, [] { return Event{}; });
    }

    auto OnDisplayUpdateEnded() -> void override {
        deliver_guarded(rasm_rhino_event_kind_display_update_ended, [] { return Event{}; });
    }

    // --- [CONTENTS]

    auto OnContentRenaming(const CRhRdkContent& content) -> void override {
        deliver_guarded(rasm_rhino_event_kind_content_renaming, [&] { return content_event(content); });
    }

    auto OnContentNotesChanging(const CRhRdkContent& content) -> void override {
        deliver_guarded(rasm_rhino_event_kind_content_notes_changing, [&] { return content_event(content); });
    }

    auto OnContentNotesChanged(const CRhRdkContent& content) -> void override {
        deliver_guarded(rasm_rhino_event_kind_content_notes_changed, [&] { return content_event(content); });
    }

    auto OnContentTagsChanging(const CRhRdkContent& content) -> void override {
        deliver_guarded(rasm_rhino_event_kind_content_tags_changing, [&] { return content_event(content); });
    }

    auto OnContentTagsChanged(const CRhRdkContent& content) -> void override {
        deliver_guarded(rasm_rhino_event_kind_content_tags_changed, [&] { return content_event(content); });
    }

    auto OnContentSelection(const CRhRdkContentArray& selected, const CRhRdkContentArray& editable, const UUID& editor) -> void override {
        deliver_guarded(rasm_rhino_event_kind_content_selection,
                        [&] { return Event{.ids = instances(selected, editable), .split = std::ranges::size(selected), .id = std::bit_cast<rasm_rhino_uuid>(editor)}; });
    }

    auto OnContentAutoDeletion(const CRhRdkDocument& rdk_document, const CRhRdkContent& content, AutoDeletionStateChange change) -> void override {
        deliver_guarded(rasm_rhino_event_kind_content_auto_deletion, [&] {
            return Event{
                .id = std::bit_cast<rasm_rhino_uuid>(content.InstanceId()),
                .document = rdk_document.RhinoDocSerial(),
                .flag = change == CRhRdkEventWatcher::AutoDeletionStateChange::Enter,
            };
        });
    }

    auto OnContentAddedByUser(const CRhRdkDocument& rdk_document, const CRhRdkContentArray& added, bool name_loaded) -> void override {
        deliver_guarded(rasm_rhino_event_kind_content_added_by_user, [&] { return Event{.ids = instances(added), .document = rdk_document.RhinoDocSerial(), .flag = name_loaded}; });
    }

    auto OnContentFilterChanged(const CRhRdkDocument& rdk_document, const CRhRdkUuidCollection& excluded) -> void override {
        deliver_guarded(rasm_rhino_event_kind_content_filter_changed, [&] { return filter_event(rdk_document, excluded); });
    }

    auto OnContentBlossomBegin(const CRhRdkBasicMaterial& material) -> void override {
        deliver_guarded(rasm_rhino_event_kind_content_blossom_begin, [&] { return content_event(material); });
    }

    auto OnContentBlossomEnd(const CRhRdkBasicMaterial* blossom) -> void override {
        deliver_guarded(rasm_rhino_event_kind_content_blossom_end, [&] { return content_event(borrowed(blossom)); });
    }

    auto OnContentGroupIdChanged(const CRhRdkContent& content, const UUID& group, const UUID& previous) -> void override {
        deliver_guarded(rasm_rhino_event_kind_content_group_id_changed, [&] {
            Event event = content_event(content);
            event.ids = {std::bit_cast<rasm_rhino_uuid>(group), std::bit_cast<rasm_rhino_uuid>(previous)};
            return event;
        });
    }

    // --- [FACTORIES]

    auto OnFactoryAdded(const CRhRdkContentFactory& factory) -> void override {
        deliver_guarded(rasm_rhino_event_kind_factory_added, [&] {
            return Event{
                .id = std::bit_cast<rasm_rhino_uuid>(factory.ContentTypeId()),
                .value = static_cast<std::uint32_t>(content_kinds.encode(factory.Kind()).value_or(rasm_rhino_content_kind_unset)),
            };
        });
    }

    auto OnAllFactoriesAdded() -> void override {
        deliver_guarded(rasm_rhino_event_kind_all_factories_added, [] { return Event{}; });
    }

    auto OnFactoryDeleting(const CRhRdkContentFactory& factory) -> void override {
        deliver_guarded(rasm_rhino_event_kind_factory_deleting, [&] {
            return Event{
                .id = std::bit_cast<rasm_rhino_uuid>(factory.ContentTypeId()),
                .value = static_cast<std::uint32_t>(content_kinds.encode(factory.Kind()).value_or(rasm_rhino_content_kind_unset)),
            };
        });
    }

    auto OnFactoryDeleted(CRhRdkContent::Kinds deleted) -> void override {
        deliver_guarded(rasm_rhino_event_kind_factory_deleted,
                        [&] { return content_kinds.encode(deleted).transform([](rasm_rhino_content_kind encoded) { return Event{.value = static_cast<std::uint32_t>(encoded)}; }); });
    }

    // --- [RENDERING]

    auto OnRenderingFinished(const IRhRdkRenderSession& session, bool success) -> void override {
        deliver_guarded(rasm_rhino_event_kind_rendering_finished,
                        [&] { return Event{.id = std::bit_cast<rasm_rhino_uuid>(session.RenderSessionId()), .document = session.RhinoDocSerialNumber(), .flag = success}; });
    }

    auto OnRenderEngineStateChanged(bool busy) -> void override {
        deliver_guarded(rasm_rhino_event_kind_render_engine_state_changed, [busy] { return Event{.flag = busy}; });
    }

    auto OnCustomEvent(const UUID& code, void*) -> void override {
        if (custom_ == code) {
            deliver_guarded(kind(), [] { return Event{}; });
        }
    }

    // --- [OBJECTS]

    auto OnUserDataTransformed(const CRhinoObject& obj) -> void override {
        deliver_guarded(rasm_rhino_event_kind_user_data_transformed, [&] { return decal_event(obj); });
    }

    auto OnCustomRenderMeshesChanged(const CRhRdkDocument& rdk_document, const CRhinoObject* object, eCRMChanged crmc) -> void override {
        deliver_guarded(rasm_rhino_event_kind_custom_render_meshes_changed, [&] {
            return render_mesh_changes.encode(crmc).transform([&](rasm_rhino_render_mesh_change encoded) {
                return Event{
                    .document = rdk_document.RhinoDocSerial(),
                    .serial = borrowed(object).transform([](const CRhinoObject& changed) { return changed.RuntimeSerialNumber(); }).value_or(0U),
                    .value = static_cast<std::uint32_t>(encoded),
                };
            });
        });
    }

    auto OnDecalAdded(const CRhinoObject& obj, const IRhRdkDecal& decal) -> void override {
        deliver_guarded(rasm_rhino_event_kind_decal_changed, [&] { return decal_event(obj, decal); });
    }

    auto OnDecalDeleted(const CRhinoObject& obj, RDK_DECAL_CRC old_decal_crc) -> void override {
        deliver_guarded(rasm_rhino_event_kind_decal_changed, [&] { return decal_event(obj, std::nullopt, old_decal_crc); });
    }

    auto OnDecalModified(const CRhinoObject& obj, const IRhRdkDecal& decal, RDK_DECAL_CRC old_decal_crc) -> void override {
        deliver_guarded(rasm_rhino_event_kind_decal_changed, [&] { return decal_event(obj, decal, old_decal_crc); });
    }

private:
    template <typename Make>
    auto deliver_guarded(rasm_rhino_event_kind event_kind, Make&& make) -> void {
        contain([&] {
            if (RhinoApp().IsHeadless() && !allows_headless_application()) {
                return;
            }
            if constexpr (std::same_as<std::invoke_result_t<Make>, std::optional<Event>>) {
                if (std::optional<Event> event = std::invoke(std::forward<Make>(make))) {
                    deliver(event_kind, *std::move(event));
                }
            } else {
                deliver(event_kind, std::invoke(std::forward<Make>(make)));
            }
        });
    }

    std::optional<ON_UUID> custom_;
};

class Render_window_watcher final : public IRhRdkRenderWindow::IEventWatcher, public Watcher {
public:
    Render_window_watcher(const Watch& watch, Hints hint)
        : Watcher{watch}, hint_{hint} {}

    // --- [EVENTS]

    auto OnRenderWindowEvent(Hints hint) -> void override {
        contain([&] {
            if (hint == hint_ && (!RhinoApp().IsHeadless() || allows_headless_application())) {
                deliver(kind(), {});
            }
        });
    }

    auto EVF(const wchar_t*, void*) -> void* override { return nullptr; }

protected:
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

private:
    Hints hint_;
    ON_UUID session_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <const ON_UUID*... Custom>
auto start_rdk_event_watcher(const Watch& watch) -> std::expected<std::shared_ptr<Watcher>, Refusal> {
    return std::make_shared<Rdk_event_watcher>(watch, std::optional<ON_UUID>{*Custom...});
}

template <IRhRdkRenderWindow::IEventWatcher::Hints Hint>
auto start_render_window_watcher(const Watch& watch) -> std::expected<std::shared_ptr<Watcher>, Refusal> {
    return std::make_shared<Render_window_watcher>(watch, Hint);
}

// --- [TABLES] --------------------------------------------------------------------------

constexpr auto rdk_sources = Correspondence{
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

}

auto rdk_factory(rasm_rhino_event_kind kind) -> std::optional<Watcher_factory> {
    const std::expected<Watcher_factory, Refusal> found = rdk_sources.decode(kind);
    return found ? std::optional{*found} : std::nullopt;
}

}
