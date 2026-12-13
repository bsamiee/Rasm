#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <thread>
#include <tuple>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"
#include "rhino/events/events.h"
#include "rhino/events/watcher.hpp"

namespace rasm::rhino::events {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto rendering_infos = Correspondence{
    Row{.encoded = rasm_rhino_rendering_info_dithering, .decoded = CRhRdkEventWatcher::ri_dithering},
    Row{.encoded = rasm_rhino_rendering_info_custom_reflective_environment, .decoded = CRhRdkEventWatcher::ri_custom_reflective_env},
    Row{.encoded = rasm_rhino_rendering_info_rhino_settings, .decoded = CRhRdkEventWatcher::ri_rhino_settings},
    Row{.encoded = rasm_rhino_rendering_info_render_channels, .decoded = CRhRdkEventWatcher::ri_render_channels},
    Row{.encoded = rasm_rhino_rendering_info_safe_frame, .decoded = CRhRdkEventWatcher::ri_safe_frame},
    Row{.encoded = rasm_rhino_rendering_info_ground_plane, .decoded = CRhRdkEventWatcher::ri_ground_plane},
    Row{.encoded = rasm_rhino_rendering_info_skylight, .decoded = CRhRdkEventWatcher::ri_skylight},
    Row{.encoded = rasm_rhino_rendering_info_sun, .decoded = CRhRdkEventWatcher::ri_sun},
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

auto instances(const CRhRdkContentArray& contents) {
    return std::span{contents}
           | std::views::filter([](const CRhRdkContent* content) static { return content != nullptr; })
           | std::views::transform([](const CRhRdkContent* content) static { return std::bit_cast<rasm_rhino_uuid>(content->InstanceId()); });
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
    std::vector<rasm_rhino_uuid> ids(static_cast<std::size_t>(walked.Count()));
    std::ranges::generate(ids, [&] {
        UUID next{};
        walked.Next(next);
        return std::bit_cast<rasm_rhino_uuid>(next);
    });
    return {.ids = std::move(ids), .document = rdk_document.RhinoDocSerial()};
}

auto factory_event(const CRhRdkContentFactory& factory) -> Event {
    return {
        .id = std::bit_cast<rasm_rhino_uuid>(factory.ContentTypeId()),
        .value = static_cast<std::uint32_t>(content_kinds.encode(factory.Kind()).value_or(rasm_rhino_content_kind_unset)),
    };
}

// --- [SERVICES] ------------------------------------------------------------------------

class Rdk_event_watcher final : public Sdk_watcher<CRhRdkEventWatcher> {
public:
    explicit Rdk_event_watcher(const Watch& watch)
        : Sdk_watcher{watch, false} {}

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

    auto OnPostEffectSettingsChanged(const CRhRdkDocument& rdk_document, const void*) -> void override {
        deliver_guarded(rasm_rhino_event_kind_post_effect_settings_changed, [&] { return Event{.document = rdk_document.RhinoDocSerial()}; });
    }

    auto OnRhinoSettingsChanged(const CRhRdkDocument& rdk_document) -> void override {
        deliver_guarded(rasm_rhino_event_kind_rhino_settings_changed, [&] { return Event{.document = rdk_document.RhinoDocSerial()}; });
    }

    auto OnDisplayUpdateBegin() -> void override {
        deliver_guarded(rasm_rhino_event_kind_display_update_begin, [] { return Event{}; }, Delivery::inline_observers);
    }

    auto OnDisplayUpdateEnded() -> void override {
        deliver_guarded(rasm_rhino_event_kind_display_update_ended, [] { return Event{}; }, Delivery::inline_observers);
    }

    // --- [CONTENTS]

    auto OnContentRenaming(const CRhRdkContent& content) -> void override { remember_text(content, rasm_rhino_content_text_name, &CRhRdkContent::InstanceName); }

    auto OnContentRenamed(const CRhRdkContent& content) -> void override { changed_text(content, rasm_rhino_content_text_name, &CRhRdkContent::InstanceName); }

    auto OnContentNotesChanging(const CRhRdkContent& content) -> void override { remember_text(content, rasm_rhino_content_text_notes, &CRhRdkContent::Notes); }

    auto OnContentNotesChanged(const CRhRdkContent& content) -> void override { changed_text(content, rasm_rhino_content_text_notes, &CRhRdkContent::Notes); }

    auto OnContentTagsChanging(const CRhRdkContent& content) -> void override { remember_text(content, rasm_rhino_content_text_tags, &CRhRdkContent::Tags); }

    auto OnContentTagsChanged(const CRhRdkContent& content) -> void override { changed_text(content, rasm_rhino_content_text_tags, &CRhRdkContent::Tags); }

    auto OnContentSelection(const CRhRdkContentArray& selected, const CRhRdkContentArray& editable, const UUID& editor) -> void override {
        deliver_guarded(
            rasm_rhino_event_kind_content_selection, [&] { return Event{.id = std::bit_cast<rasm_rhino_uuid>(editor)}.with_groups(&Event::ids, instances(selected), instances(editable)); });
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
        deliver_guarded(rasm_rhino_event_kind_content_added_by_user,
            [&] { return Event{.ids = instances(added) | std::ranges::to<std::vector>(), .document = rdk_document.RhinoDocSerial(), .flag = name_loaded}; });
    }

    auto OnContentFilterChanged(const CRhRdkDocument& rdk_document, const CRhRdkUuidCollection& excluded) -> void override {
        deliver_guarded(rasm_rhino_event_kind_content_filter_changed, [&] { return filter_event(rdk_document, excluded); });
    }

    auto OnContentBlossomBegin(const CRhRdkBasicMaterial& material) -> void override {
        deliver_guarded(rasm_rhino_event_kind_content_blossom_begin, [&] { return content_event(material); }, Delivery::inline_observers);
    }

    auto OnContentBlossomEnd(const CRhRdkBasicMaterial* blossom) -> void override {
        deliver_guarded(rasm_rhino_event_kind_content_blossom_end, [&] { return content_event(borrowed(blossom)); }, Delivery::inline_observers);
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
        deliver_guarded(rasm_rhino_event_kind_factory_added, [&] { return factory_event(factory); });
    }

    auto OnAllFactoriesAdded() -> void override {
        deliver_guarded(rasm_rhino_event_kind_all_factories_added, [] { return Event{}; });
    }

    auto OnFactoryDeleting(const CRhRdkContentFactory& factory) -> void override {
        deliver_guarded(rasm_rhino_event_kind_factory_deleting, [&] { return factory_event(factory); }, Delivery::inline_observers);
    }

    auto OnFactoryDeleted(CRhRdkContent::Kinds deleted) -> void override {
        deliver_guarded(
            rasm_rhino_event_kind_factory_deleted,
            [&] { return content_kinds.encode(deleted).transform([](rasm_rhino_content_kind encoded) { return Event{.value = static_cast<std::uint32_t>(encoded)}; }); },
            Delivery::inline_observers);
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
        const auto kind = code == uuidEventAsynchronousBakingCompleted ? std::optional{rasm_rhino_event_kind_asynchronous_baking_completed}
                          : code == uuidEventPostEffectParamChanged    ? std::optional{rasm_rhino_event_kind_post_effect_param_changed}
                                                                       : std::nullopt;
        std::ranges::for_each(kind, [this](rasm_rhino_event_kind raised) { deliver_guarded(raised, [] static { return Event{}; }); });
    }

    // --- [OBJECTS]

    auto TextureMappingTableEvent(const CRhRdkDocument& rdk_document, const ON_TextureMapping& mapping) -> void override {
        deliver_guarded(rasm_rhino_event_kind_texture_mapping_table_changed, [&] { return Event{.id = std::bit_cast<rasm_rhino_uuid>(mapping.Id()), .document = rdk_document.RhinoDocSerial()}; });
    }

    auto OnModifyObjectTextureMapping(const CRhRdkDocument& rdk_document, const CRhinoObject& object) -> void override {
        deliver_guarded(rasm_rhino_event_kind_object_texture_mapping_changed,
            [&] { return Event{.id = std::bit_cast<rasm_rhino_uuid>(object.Id()), .document = rdk_document.RhinoDocSerial(), .serial = object.RuntimeSerialNumber()}; });
    }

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
    struct Text_key {
        std::thread::id thread;
        std::array<std::byte, sizeof(ON_UUID)> instance;
        std::uint32_t document;
        rasm_rhino_content_text field;

        explicit Text_key(const CRhRdkContent& content, rasm_rhino_content_text text)
            : thread{std::this_thread::get_id()}, instance{std::bit_cast<decltype(instance)>(content.InstanceId())}, document{CRhinoDoc::RuntimeSerialNumber(content.DocumentAssoc())}, field{text} {}

        auto operator<=>(const Text_key&) const = default;
    };

    template <std::invocable Make>
    auto deliver_guarded(rasm_rhino_event_kind kind, Make make, Delivery mode = Delivery::posted) const -> void {
        deliver(
            kind,
            [&] -> std::optional<Event> {
                auto event = allows_headless_application() || !RhinoApp().IsHeadless() ? std::optional<Event>{std::invoke(make)} : std::nullopt;
                return std::move(event).and_then([&](Event&& payload) -> std::optional<Event> {
                    const bool permitted =
                        allows_headless_documents() || payload.document == 0U || !borrowed(CRhinoDoc::FromRuntimeSerialNumber(payload.document)).transform(&CRhinoDoc::IsHeadless).value_or(false);
                    return permitted ? std::optional{std::move(payload)} : std::nullopt;
                });
            },
            mode);
    }

    auto remember_text(const CRhRdkContent& content, rasm_rhino_content_text field, ON_wString (CRhRdkContent::*read)() const) -> void {
        contain([&] {
            const auto held = interested(rasm_rhino_event_kind_content_text_changed) ? std::optional{std::invoke(read, content)} : std::nullopt;
            std::ranges::for_each(held, [&](const ON_wString& text) {
                const Text_key key{content, field};
                text_gate_.run([&] {
                    const auto prior = previous_text_.find(key);
                    prior == previous_text_.end() ? static_cast<void>(previous_text_.emplace(key, std::vector<ON_wString>{text})) : prior->second.push_back(text);
                });
            });
        });
    }

    auto take_text(const Text_key& key) -> std::optional<ON_wString> {
        return text_gate_.run([&] -> std::optional<ON_wString> {
            const auto held = previous_text_.find(key);
            return held == previous_text_.end() ? std::nullopt : [&] {
                auto old = std::move(held->second.back());
                held->second.pop_back();
                const auto removed = held->second.empty() ? previous_text_.extract(held) : decltype(previous_text_)::node_type{};
                return std::optional{std::move(old)};
            }();
        });
    }

    auto changed_text(const CRhRdkContent& content, rasm_rhino_content_text field, ON_wString (CRhRdkContent::*read)() const) -> void {
        contain([&] {
            const auto before = take_text(Text_key{content, field});
            deliver_guarded(rasm_rhino_event_kind_content_text_changed, [&] {
                return before.and_then([&](const ON_wString& old) -> std::optional<Event> {
                    const auto current = std::invoke(read, content);
                    auto event = content_event(content);
                    event.value = std::to_underlying(field);
                    return old == current ? std::nullopt : std::optional{std::move(event).with_groups(&Event::text, utf16_of(old), utf16_of(current))};
                });
            });
        });
    }

    Event_gate text_gate_;
    std::map<Text_key, std::vector<ON_wString>> previous_text_;
};

constexpr auto render_window_events = Correspondence{
    Row{.encoded = rasm_rhino_event_kind_render_window_channel, .decoded = IRhRdkRenderWindow::IEventWatcher::Hints::Channel},
    Row{.encoded = rasm_rhino_event_kind_render_window_session_state, .decoded = IRhRdkRenderWindow::IEventWatcher::Hints::SessionState},
    Row{.encoded = rasm_rhino_event_kind_render_window_post_effect_progress, .decoded = IRhRdkRenderWindow::IEventWatcher::Hints::PostEffectProgress},
    Row{.encoded = rasm_rhino_event_kind_render_window_histogram, .decoded = IRhRdkRenderWindow::IEventWatcher::Hints::Histogram},
    Row{.encoded = rasm_rhino_event_kind_render_window_post_effect_on_off, .decoded = IRhRdkRenderWindow::IEventWatcher::Hints::PostEffectOnOff},
};

class Render_window_watcher final : public IRhRdkRenderWindow::IEventWatcher, public Watcher {
public:
    using Watcher::Watcher;

    auto OnRenderWindowEvent(Hints hint) -> void override {
        std::ranges::for_each(render_window_events.encode(hint), [this](rasm_rhino_event_kind kind) {
            deliver(kind, [this] -> std::optional<Event> {
                return allows_headless_application() || !RhinoApp().IsHeadless()
                           ? std::optional{Event{.id = std::bit_cast<rasm_rhino_uuid>(configuration().subject), .document = document_.load(std::memory_order_relaxed)}}
                           : std::nullopt;
            });
        });
    }

    auto EVF(const wchar_t*, void*) -> void* override { return nullptr; }

    auto enable() -> std::expected<void, Refusal> override {
        return present(::RhRdkFindRenderWindow(configuration().subject), Refusal::missing).transform([this](IRhRdkRenderWindow& window) {
            const auto serial = borrowed(window.RenderSession()).transform(&IRhRdkRenderSession::RhinoDocSerialNumber).value_or(0U);
            document_.store(serial, std::memory_order_relaxed);
            const bool allowed = allows_headless_documents() || !borrowed(CRhinoDoc::FromRuntimeSerialNumber(serial)).transform(&CRhinoDoc::IsHeadless).value_or(false);
            const auto target = allowed ? borrowed(&window) : std::nullopt;
            registered_ = target.has_value();
            std::ranges::for_each(target, [this](IRhRdkRenderWindow& held) { held.RegisterEventWatcher(*this); });
        });
    }

    auto disable() -> void override {
        const auto window = std::exchange(registered_, false) ? borrowed(::RhRdkFindRenderWindow(configuration().subject)) : std::nullopt;
        std::ranges::for_each(window, [this](IRhRdkRenderWindow& held) { held.UnregisterEventWatcher(*this); });
    }

private:
    std::atomic<std::uint32_t> document_{0U};
    bool registered_{false};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto start_rdk_event_watcher(const Watch& watch) -> std::shared_ptr<Watcher> { return std::make_shared<Rdk_event_watcher>(watch); }

auto start_render_window_watcher(const Watch& watch) -> std::shared_ptr<Watcher> { return std::make_shared<Render_window_watcher>(watch); }

}

auto rdk_factory(rasm_rhino_event_kind kind) -> std::optional<Watcher_factory> {
    constexpr auto kinds = bits_between(rasm_rhino_event_kind_lazy_timer, rasm_rhino_event_kind_texture_mapping_table_changed);
    return (kinds & bit_for(kind)) != 0U                 ? std::optional{Watcher_factory{.kinds = kinds, .make = start_rdk_event_watcher}}
           : (render_window_kinds & bit_for(kind)) != 0U ? std::optional{Watcher_factory{.kinds = render_window_kinds, .make = start_render_window_watcher}}
                                                         : std::nullopt;
}

}
