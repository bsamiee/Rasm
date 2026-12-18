#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <map>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <thread>
#include <utility>
#include <vector>

#include "rhino/events/events.h"
#include "rhino/events/watchers.hpp"
#include "rhino/render/holds.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"

namespace rhino::events {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto rendering_infos = values::Correspondence{
    values::Row{.encoded = rhino_rendering_info_dithering, .decoded = CRhRdkEventWatcher::ri_dithering},
    values::Row{.encoded = rhino_rendering_info_custom_reflective_environment, .decoded = CRhRdkEventWatcher::ri_custom_reflective_env},
    values::Row{.encoded = rhino_rendering_info_rhino_settings, .decoded = CRhRdkEventWatcher::ri_rhino_settings},
    values::Row{.encoded = rhino_rendering_info_background_environment, .decoded = CRhRdkEventWatcher::ri_background_env},
    values::Row{.encoded = rhino_rendering_info_custom_skylight_environment, .decoded = CRhRdkEventWatcher::ri_custom_skylight_env},
    values::Row{.encoded = rhino_rendering_info_gamma_linear_workflow, .decoded = CRhRdkEventWatcher::ri_gamma_linear_workflow},
    values::Row{.encoded = rhino_rendering_info_post_effects, .decoded = CRhRdkEventWatcher::ri_post_effects},
    values::Row{.encoded = rhino_rendering_info_render_channels, .decoded = CRhRdkEventWatcher::ri_render_channels},
    values::Row{.encoded = rhino_rendering_info_safe_frame, .decoded = CRhRdkEventWatcher::ri_safe_frame},
    values::Row{.encoded = rhino_rendering_info_ground_plane, .decoded = CRhRdkEventWatcher::ri_ground_plane},
    values::Row{.encoded = rhino_rendering_info_skylight, .decoded = CRhRdkEventWatcher::ri_skylight},
    values::Row{.encoded = rhino_rendering_info_sun, .decoded = CRhRdkEventWatcher::ri_sun}
};

constexpr auto render_mesh_changes = values::Correspondence{
    values::Row{.encoded = rhino_render_mesh_change_single_object, .decoded = CRhRdkEventWatcher::eCRMChanged::kSingleObject},
    values::Row{.encoded = rhino_render_mesh_change_whole_document, .decoded = CRhRdkEventWatcher::eCRMChanged::kWholeDocument},
    values::Row{.encoded = rhino_render_mesh_change_document_render_meshes, .decoded = CRhRdkEventWatcher::eCRMChanged::kDocumentRenderMeshes}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto instances(const CRhRdkContentArray& contents) {
    return std::span{contents}
           | std::views::filter([](const CRhRdkContent* content) static { return content != nullptr; })
           | std::views::transform([](const CRhRdkContent* content) static { return std::bit_cast<rhino_uuid>(content->InstanceId()); });
}

auto decal_event(const CRhinoObject& object, std::optional<const IRhRdkDecal&> decal = std::nullopt, RDK_DECAL_CRC previous = 0U) -> Event {
    return {.document = object.DocumentRuntimeSerialNumber(), .serial = object.RuntimeSerialNumber(), .value = decal.transform(&IRhRdkDecal::CRC).value_or(0U), .previous = previous};
}

auto content_event(std::optional<const CRhRdkContent&> content, std::uint32_t value = 0U, std::vector<rhino_uuid> ids = {}) -> Event {
    return {
        .ids = std::move(ids),
        .id = content.transform([](const CRhRdkContent& held) static { return std::bit_cast<rhino_uuid>(held.InstanceId()); }).value_or(rhino_uuid{}),
        .document = content.transform([](const CRhRdkContent& held) static { return CRhinoDoc::RuntimeSerialNumber(held.DocumentAssoc()); }).value_or(0U),
        .value = value
    };
}

auto filter_event(const CRhRdkDocument& rdk_document, const CRhRdkUuidCollection& excluded) -> Event {
    CRhRdkUuidCollection walked{excluded};
    walked.ResetIterator();
    const auto count = static_cast<std::size_t>(std::max(0, walked.Count()));
    std::vector<rhino_uuid> ids;
    ids.reserve(count);
    std::ranges::for_each(std::views::indices(count), [&](std::size_t) {
        UUID next{};
        const auto id = walked.Next(next) ? std::optional{std::bit_cast<rhino_uuid>(next)} : std::nullopt;
        std::ranges::for_each(id, [&](const rhino_uuid& found) { ids.push_back(found); });
    });
    return {.ids = std::move(ids), .document = rdk_document.RhinoDocSerial()};
}

auto factory_event(const CRhRdkContentFactory& factory) -> Event {
    return {.id = std::bit_cast<rhino_uuid>(factory.ContentTypeId()), .value = static_cast<std::uint32_t>(render::content_kinds.encode(factory.Kind()).value_or(rhino_content_kind_unset))};
}

// --- [SERVICES] ------------------------------------------------------------------------

class Rendering_watcher final : public CRhRdkEventWatcher, public Watcher {
public:
    Rendering_watcher()
        : CRhRdkEventWatcher{false}, Watcher{rendering_kinds} {}

    Rendering_watcher(const Rendering_watcher&) = delete;
    auto operator=(const Rendering_watcher&) -> Rendering_watcher& = delete;
    Rendering_watcher(Rendering_watcher&&) = delete;
    auto operator=(Rendering_watcher&&) -> Rendering_watcher& = delete;

    ~Rendering_watcher() override {
        values::contain([this] { Enable(false); });
    }

    // --- [DOCUMENTS]

    auto OnLazyTimer() -> void override {
        deliver(rhino_event_kind_lazy_timer, [] { return Event{}; });
    }

    auto OnRenderingSettingsChanged(const CRhRdkDocument& rdk_document, rendering_info info, const void*) -> void override {
        deliver(rhino_event_kind_rendering_settings_changed, [&] {
            return rendering_infos.encode(info).transform([&](rhino_rendering_info encoded) { return Event{.document = rdk_document.RhinoDocSerial(), .value = static_cast<std::uint32_t>(encoded)}; });
        });
    }

    auto OnPostEffectSettingsChanged(const CRhRdkDocument& rdk_document, const void*) -> void override {
        deliver(rhino_event_kind_post_effect_settings_changed, [&] { return Event{.document = rdk_document.RhinoDocSerial()}; });
    }

    auto OnRhinoSettingsChanged(const CRhRdkDocument& rdk_document) -> void override {
        deliver(rhino_event_kind_rhino_settings_changed, [&] { return Event{.document = rdk_document.RhinoDocSerial()}; });
    }

    auto OnDisplayUpdateBegin() -> void override {
        deliver(rhino_event_kind_display_update_begin, [] { return Event{}; });
    }

    auto OnDisplayUpdateEnded() -> void override {
        deliver(rhino_event_kind_display_update_ended, [] { return Event{}; });
    }

    // --- [CONTENTS]

    auto OnContentRenaming(const CRhRdkContent& content) -> void override { remember_text(content, rhino_content_text_name, &CRhRdkContent::InstanceName); }

    auto OnContentRenamed(const CRhRdkContent& content) -> void override { changed_text(content, rhino_content_text_name, &CRhRdkContent::InstanceName); }

    auto OnContentNotesChanging(const CRhRdkContent& content) -> void override { remember_text(content, rhino_content_text_notes, &CRhRdkContent::Notes); }

    auto OnContentNotesChanged(const CRhRdkContent& content) -> void override { changed_text(content, rhino_content_text_notes, &CRhRdkContent::Notes); }

    auto OnContentTagsChanging(const CRhRdkContent& content) -> void override { remember_text(content, rhino_content_text_tags, &CRhRdkContent::Tags); }

    auto OnContentTagsChanged(const CRhRdkContent& content) -> void override { changed_text(content, rhino_content_text_tags, &CRhRdkContent::Tags); }

    auto OnContentSelection(const CRhRdkContentArray& selected, const CRhRdkContentArray& editable, const UUID& editor) -> void override {
        deliver(rhino_event_kind_content_selection, [&] { return Event{.id = std::bit_cast<rhino_uuid>(editor)}.with_groups(&Event::ids, instances(selected), instances(editable)); });
    }

    auto OnContentAutoDeletion(const CRhRdkDocument& rdk_document, const CRhRdkContent& content, AutoDeletionStateChange change) -> void override {
        deliver(rhino_event_kind_content_auto_deletion, [&] {
            return Event{.id = std::bit_cast<rhino_uuid>(content.InstanceId()), .document = rdk_document.RhinoDocSerial(), .flag = change == CRhRdkEventWatcher::AutoDeletionStateChange::Enter};
        });
    }

    auto OnContentAddedByUser(const CRhRdkDocument& rdk_document, const CRhRdkContentArray& added, bool name_loaded) -> void override {
        deliver(
            rhino_event_kind_content_added_by_user, [&] { return Event{.ids = instances(added) | std::ranges::to<std::vector>(), .document = rdk_document.RhinoDocSerial(), .flag = name_loaded}; });
    }

    auto OnContentFilterChanged(const CRhRdkDocument& rdk_document, const CRhRdkUuidCollection& excluded) -> void override {
        deliver(rhino_event_kind_content_filter_changed, [&] { return filter_event(rdk_document, excluded); });
    }

    auto OnContentBlossomBegin(const CRhRdkBasicMaterial& material) -> void override {
        deliver(rhino_event_kind_content_blossom_begin, [&] { return content_event(material); });
    }

    auto OnContentBlossomEnd(const CRhRdkBasicMaterial* blossom) -> void override {
        deliver(rhino_event_kind_content_blossom_end, [&] { return content_event(values::borrowed(blossom)); });
    }

    auto OnContentGroupIdChanged(const CRhRdkContent& content, const UUID& group, const UUID& previous) -> void override {
        deliver(rhino_event_kind_content_group_id_changed, [&] { return content_event(content, 0U, {std::bit_cast<rhino_uuid>(group), std::bit_cast<rhino_uuid>(previous)}); });
    }

    // --- [FACTORIES]

    auto OnFactoryAdded(const CRhRdkContentFactory& factory) -> void override {
        deliver(rhino_event_kind_factory_added, [&] { return factory_event(factory); });
    }

    auto OnAllFactoriesAdded() -> void override {
        deliver(rhino_event_kind_all_factories_added, [] { return Event{}; });
    }

    auto OnFactoryDeleting(const CRhRdkContentFactory& factory) -> void override {
        deliver(rhino_event_kind_factory_deleting, [&] { return factory_event(factory); });
    }

    auto OnFactoryDeleted(CRhRdkContent::Kinds deleted) -> void override {
        deliver(rhino_event_kind_factory_deleted,
            [&] { return render::content_kinds.encode(deleted).transform([](rhino_content_kind encoded) { return Event{.value = static_cast<std::uint32_t>(encoded)}; }); });
    }

    // --- [RENDERING]

    auto OnRenderingFinished(const IRhRdkRenderSession& session, bool success) -> void override {
        deliver(rhino_event_kind_rendering_finished, [&] { return Event{.id = std::bit_cast<rhino_uuid>(session.RenderSessionId()), .document = session.RhinoDocSerialNumber(), .flag = success}; });
    }

    auto OnRenderEngineStateChanged(bool busy) -> void override {
        deliver(rhino_event_kind_render_engine_state_changed, [busy] { return Event{.flag = busy}; });
    }

    auto OnRenderWindowCloned(const UUID& original, const UUID& clone) -> void override {
        deliver(rhino_event_kind_render_window_cloned, [&] { return Event{.ids = {std::bit_cast<rhino_uuid>(clone)}, .id = std::bit_cast<rhino_uuid>(original)}; });
    }

    auto OnCustomEvent(const UUID& code, void*) -> void override {
        const values::Protected_region region;
        const auto send = [this](rhino_event_kind kind) { deliver(kind, [] static { return Event{}; }); };
        constexpr auto ignore = [] static noexcept {};
        code == uuidEventAsynchronousBakingCompleted ? send(rhino_event_kind_asynchronous_baking_completed)
        : code == uuidEventPostEffectParamChanged    ? send(rhino_event_kind_post_effect_param_changed)
                                                     : ignore();
    }

    // --- [OBJECTS]

    auto TextureMappingTableEvent(const CRhRdkDocument& rdk_document, const ON_TextureMapping& mapping) -> void override {
        deliver(rhino_event_kind_texture_mapping_table_changed, [&] { return Event{.id = std::bit_cast<rhino_uuid>(mapping.Id()), .document = rdk_document.RhinoDocSerial()}; });
    }

    auto OnModifyObjectTextureMapping(const CRhRdkDocument& rdk_document, const CRhinoObject& object) -> void override {
        deliver(rhino_event_kind_object_texture_mapping_changed,
            [&] { return Event{.id = std::bit_cast<rhino_uuid>(object.Id()), .document = rdk_document.RhinoDocSerial(), .serial = object.RuntimeSerialNumber()}; });
    }

    auto OnUserDataTransformed(const CRhinoObject& obj) -> void override {
        deliver(rhino_event_kind_user_data_transformed, [&] { return Event{.document = obj.DocumentRuntimeSerialNumber(), .serial = obj.RuntimeSerialNumber()}; });
    }

    auto OnCustomRenderMeshesChanged(const CRhRdkDocument& rdk_document, const CRhinoObject* object, eCRMChanged crmc) -> void override {
        deliver(rhino_event_kind_custom_render_meshes_changed, [&] {
            return render_mesh_changes.encode(crmc).transform([&](rhino_render_mesh_change encoded) {
                return Event{
                    .document = rdk_document.RhinoDocSerial(),
                    .serial = values::borrowed(object).transform([](const CRhinoObject& changed) { return changed.RuntimeSerialNumber(); }).value_or(0U),
                    .value = static_cast<std::uint32_t>(encoded)
                };
            });
        });
    }

    auto OnDecalAdded(const CRhinoObject& obj, const IRhRdkDecal& decal) -> void override {
        deliver(rhino_event_kind_decal_changed, [&] { return decal_event(obj, decal); });
    }

    auto OnDecalDeleted(const CRhinoObject& obj, RDK_DECAL_CRC old_decal_crc) -> void override {
        deliver(rhino_event_kind_decal_changed, [&] { return decal_event(obj, std::nullopt, old_decal_crc); });
    }

    auto OnDecalModified(const CRhinoObject& obj, const IRhRdkDecal& decal, RDK_DECAL_CRC old_decal_crc) -> void override {
        deliver(rhino_event_kind_decal_changed, [&] { return decal_event(obj, decal, old_decal_crc); });
    }

private:
    struct Text_key {
        std::thread::id thread;
        std::array<std::byte, sizeof(ON_UUID)> instance;
        std::uint32_t document;
        rhino_content_text field;

        explicit Text_key(const CRhRdkContent& content, rhino_content_text text)
            : thread{std::this_thread::get_id()}, instance{std::bit_cast<decltype(instance)>(content.InstanceId())}, document{CRhinoDoc::RuntimeSerialNumber(content.DocumentAssoc())}, field{text} {}

        auto operator<=>(const Text_key&) const = default;
    };

    auto attach() -> std::expected<void, values::Rhino_error> override {
        return render::require_rdk(values::Rhino_error::declined).and_then([this] {
            Enable(true);
            return values::require(IsEnabled(), values::Rhino_error::declined);
        });
    }

    auto remember_text(const CRhRdkContent& content, rhino_content_text field, ON_wString (CRhRdkContent::*read)() const) -> void {
        const values::Protected_region region;
        values::contain([&] {
            const auto record = [&] {
                const Text_key key{content, field};
                auto text = std::invoke(read, content);
                text_gate_.run([&] { prior_texts_.emplace(key, std::move(text)); });
            };
            constexpr auto skip = [] static noexcept {};
            interested(rhino_event_kind_content_text_changed) ? record() : skip();
        });
    }

    auto take_text(const Text_key& key) -> std::optional<ON_wString> {
        return text_gate_.run([&] {
            const auto [first, last] = prior_texts_.equal_range(key);
            return first == last ? std::nullopt : std::optional{std::move(prior_texts_.extract(std::prev(last)).mapped())};
        });
    }

    auto changed_text(const CRhRdkContent& content, rhino_content_text field, ON_wString (CRhRdkContent::*read)() const) -> void {
        const values::Protected_region region;
        values::contain([&] {
            std::ranges::for_each(take_text(Text_key{content, field}), [&](const ON_wString& old) {
                deliver(rhino_event_kind_content_text_changed, [&] {
                    const auto current = std::invoke(read, content);
                    return old == current ? std::nullopt : std::optional{content_event(content, std::to_underlying(field)).with_texts(old, current)};
                });
            });
        });
    }

    values::Unfair_lock text_gate_;
    std::multimap<Text_key, ON_wString> prior_texts_;
};

constexpr auto render_window_events = values::Correspondence{
    values::Row{.encoded = rhino_event_kind_render_window_channel, .decoded = IRhRdkRenderWindow::IEventWatcher::Hints::Channel},
    values::Row{.encoded = rhino_event_kind_render_window_session_state, .decoded = IRhRdkRenderWindow::IEventWatcher::Hints::SessionState},
    values::Row{.encoded = rhino_event_kind_render_window_post_effect_progress, .decoded = IRhRdkRenderWindow::IEventWatcher::Hints::PostEffectProgress},
    values::Row{.encoded = rhino_event_kind_render_window_histogram, .decoded = IRhRdkRenderWindow::IEventWatcher::Hints::Histogram},
    values::Row{.encoded = rhino_event_kind_render_window_post_effect_on_off, .decoded = IRhRdkRenderWindow::IEventWatcher::Hints::PostEffectOnOff}
};

class Render_window_watcher final : public IRhRdkRenderWindow::IEventWatcher, public Watcher {
public:
    explicit Render_window_watcher(const ON_UUID& subject)
        : Watcher{render_window_kinds, subject} {}

    Render_window_watcher(const Render_window_watcher&) = delete;
    auto operator=(const Render_window_watcher&) -> Render_window_watcher& = delete;
    Render_window_watcher(Render_window_watcher&&) = delete;
    auto operator=(Render_window_watcher&&) -> Render_window_watcher& = delete;

    ~Render_window_watcher() override {
        values::contain([this] {
            const auto unregister = [this] {
                std::ranges::for_each(values::borrowed(::RhRdkFindRenderWindow(subject())), [this](IRhRdkRenderWindow& window) { window.UnregisterEventWatcher(*this); });
            };
            constexpr auto skip = [] static noexcept {};
            document_.load(std::memory_order_relaxed).has_value() ? unregister() : skip();
        });
    }

    auto OnRenderWindowEvent(Hints hint) -> void override {
        const values::Protected_region region;
        std::ranges::for_each(render_window_events.encode(hint),
            [this](rhino_event_kind kind) { deliver(kind, [this] { return Event{.id = std::bit_cast<rhino_uuid>(subject()), .document = document_.load(std::memory_order_relaxed).value_or(0U)}; }); });
    }

    auto EVF(const wchar_t*, void*) -> void* override { return nullptr; }

private:
    auto attach() -> std::expected<void, values::Rhino_error> override {
        return render::require_rdk(values::Rhino_error::missing)
            .and_then([this] { return values::present(::RhRdkFindRenderWindow(subject()), values::Rhino_error::missing); })
            .transform([this](IRhRdkRenderWindow& window) {
                document_.store(values::borrowed(window.RenderSession()).transform(&IRhRdkRenderSession::RhinoDocSerialNumber).value_or(0U), std::memory_order_relaxed);
                window.RegisterEventWatcher(*this);
            });
    }

    std::atomic<std::optional<std::uint32_t>> document_{};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto rendering_watcher() -> std::shared_ptr<Watcher> { return std::make_shared<Rendering_watcher>(); }

auto render_window_watcher(const ON_UUID& subject) -> std::shared_ptr<Watcher> { return std::make_shared<Render_window_watcher>(subject); }

}
