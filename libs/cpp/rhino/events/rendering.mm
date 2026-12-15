#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <thread>
#include <utility>
#include <vector>

#include "rhino/events/events.h"
#include "rhino/events/watchers.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"
#include "rhino/values/retirement.hpp"

namespace rhino::events {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto rendering_infos = values::Correspondence{
    values::Row{.encoded = rasm_rhino_rendering_info_dithering, .decoded = CRhRdkEventWatcher::ri_dithering},
    values::Row{.encoded = rasm_rhino_rendering_info_custom_reflective_environment, .decoded = CRhRdkEventWatcher::ri_custom_reflective_env},
    values::Row{.encoded = rasm_rhino_rendering_info_rhino_settings, .decoded = CRhRdkEventWatcher::ri_rhino_settings},
    values::Row{.encoded = rasm_rhino_rendering_info_background_environment, .decoded = CRhRdkEventWatcher::ri_background_env},
    values::Row{.encoded = rasm_rhino_rendering_info_custom_skylight_environment, .decoded = CRhRdkEventWatcher::ri_custom_skylight_env},
    values::Row{.encoded = rasm_rhino_rendering_info_gamma_linear_workflow, .decoded = CRhRdkEventWatcher::ri_gamma_linear_workflow},
    values::Row{.encoded = rasm_rhino_rendering_info_post_effects, .decoded = CRhRdkEventWatcher::ri_post_effects}
};

constexpr auto render_mesh_changes = values::Correspondence{
    values::Row{.encoded = rasm_rhino_render_mesh_change_single_object, .decoded = CRhRdkEventWatcher::eCRMChanged::kSingleObject},
    values::Row{.encoded = rasm_rhino_render_mesh_change_whole_document, .decoded = CRhRdkEventWatcher::eCRMChanged::kWholeDocument},
    values::Row{.encoded = rasm_rhino_render_mesh_change_document_render_meshes, .decoded = CRhRdkEventWatcher::eCRMChanged::kDocumentRenderMeshes}
};

constexpr auto content_kinds = values::Correspondence{
    values::Row{.encoded = rasm_rhino_content_kind_unset, .decoded = CRhRdkContent::Kinds::Unset},
    values::Row{.encoded = rasm_rhino_content_kind_material, .decoded = CRhRdkContent::Kinds::Material},
    values::Row{.encoded = rasm_rhino_content_kind_environment, .decoded = CRhRdkContent::Kinds::Environment},
    values::Row{.encoded = rasm_rhino_content_kind_texture, .decoded = CRhRdkContent::Kinds::Texture}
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

auto content_event(std::optional<const CRhRdkContent&> content, std::uint32_t value = 0U, std::vector<rasm_rhino_uuid> ids = {}) -> Event {
    return {
        .ids = std::move(ids),
        .id = content.transform([](const CRhRdkContent& held) static { return std::bit_cast<rasm_rhino_uuid>(held.InstanceId()); }).value_or(rasm_rhino_uuid{}),
        .document = content.transform([](const CRhRdkContent& held) static { return CRhinoDoc::RuntimeSerialNumber(held.DocumentAssoc()); }).value_or(0U),
        .value = value
    };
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
    return {.id = std::bit_cast<rasm_rhino_uuid>(factory.ContentTypeId()), .value = static_cast<std::uint32_t>(content_kinds.encode(factory.Kind()).value_or(rasm_rhino_content_kind_unset))};
}

// --- [SERVICES] ------------------------------------------------------------------------

class Rendering_watcher final : public CRhRdkEventWatcher, public Watcher {
public:
    Rendering_watcher()
        : CRhRdkEventWatcher{false}, Watcher{rendering_kinds} {}

    // --- [DOCUMENTS]

    auto OnLazyTimer() -> void override {
        deliver(rasm_rhino_event_kind_lazy_timer, [] { return Event{}; });
    }

    auto OnRenderingSettingsChanged(const CRhRdkDocument& rdk_document, rendering_info info, const void*) -> void override {
        deliver(rasm_rhino_event_kind_rendering_settings_changed, [&] {
            return rendering_infos.encode(info).transform(
                [&](rasm_rhino_rendering_info encoded) { return Event{.document = rdk_document.RhinoDocSerial(), .value = static_cast<std::uint32_t>(encoded)}; });
        });
    }

    auto OnPostEffectSettingsChanged(const CRhRdkDocument& rdk_document, const void*) -> void override {
        deliver(rasm_rhino_event_kind_post_effect_settings_changed, [&] { return Event{.document = rdk_document.RhinoDocSerial()}; });
    }

    auto OnRhinoSettingsChanged(const CRhRdkDocument& rdk_document) -> void override {
        deliver(rasm_rhino_event_kind_rhino_settings_changed, [&] { return Event{.document = rdk_document.RhinoDocSerial()}; });
    }

    auto OnDisplayUpdateBegin() -> void override {
        deliver(rasm_rhino_event_kind_display_update_begin, [] { return Event{}; });
    }

    auto OnDisplayUpdateEnded() -> void override {
        deliver(rasm_rhino_event_kind_display_update_ended, [] { return Event{}; });
    }

    // --- [CONTENTS]

    auto OnContentRenaming(const CRhRdkContent& content) -> void override { remember_text(content, rasm_rhino_content_text_name, &CRhRdkContent::InstanceName); }

    auto OnContentRenamed(const CRhRdkContent& content) -> void override { changed_text(content, rasm_rhino_content_text_name, &CRhRdkContent::InstanceName); }

    auto OnContentNotesChanging(const CRhRdkContent& content) -> void override { remember_text(content, rasm_rhino_content_text_notes, &CRhRdkContent::Notes); }

    auto OnContentNotesChanged(const CRhRdkContent& content) -> void override { changed_text(content, rasm_rhino_content_text_notes, &CRhRdkContent::Notes); }

    auto OnContentTagsChanging(const CRhRdkContent& content) -> void override { remember_text(content, rasm_rhino_content_text_tags, &CRhRdkContent::Tags); }

    auto OnContentTagsChanged(const CRhRdkContent& content) -> void override { changed_text(content, rasm_rhino_content_text_tags, &CRhRdkContent::Tags); }

    auto OnContentSelection(const CRhRdkContentArray& selected, const CRhRdkContentArray& editable, const UUID& editor) -> void override {
        deliver(rasm_rhino_event_kind_content_selection, [&] { return Event{.id = std::bit_cast<rasm_rhino_uuid>(editor)}.with_groups(&Event::ids, instances(selected), instances(editable)); });
    }

    auto OnContentAutoDeletion(const CRhRdkDocument& rdk_document, const CRhRdkContent& content, AutoDeletionStateChange change) -> void override {
        deliver(rasm_rhino_event_kind_content_auto_deletion, [&] {
            return Event{.id = std::bit_cast<rasm_rhino_uuid>(content.InstanceId()), .document = rdk_document.RhinoDocSerial(), .flag = change == CRhRdkEventWatcher::AutoDeletionStateChange::Enter};
        });
    }

    auto OnContentAddedByUser(const CRhRdkDocument& rdk_document, const CRhRdkContentArray& added, bool name_loaded) -> void override {
        deliver(rasm_rhino_event_kind_content_added_by_user,
            [&] { return Event{.ids = instances(added) | std::ranges::to<std::vector>(), .document = rdk_document.RhinoDocSerial(), .flag = name_loaded}; });
    }

    auto OnContentFilterChanged(const CRhRdkDocument& rdk_document, const CRhRdkUuidCollection& excluded) -> void override {
        deliver(rasm_rhino_event_kind_content_filter_changed, [&] { return filter_event(rdk_document, excluded); });
    }

    auto OnContentBlossomBegin(const CRhRdkBasicMaterial& material) -> void override {
        deliver(rasm_rhino_event_kind_content_blossom_begin, [&] { return content_event(material); });
    }

    auto OnContentBlossomEnd(const CRhRdkBasicMaterial* blossom) -> void override {
        deliver(rasm_rhino_event_kind_content_blossom_end, [&] { return content_event(values::borrowed(blossom)); });
    }

    auto OnContentGroupIdChanged(const CRhRdkContent& content, const UUID& group, const UUID& previous) -> void override {
        deliver(rasm_rhino_event_kind_content_group_id_changed, [&] { return content_event(content, 0U, {std::bit_cast<rasm_rhino_uuid>(group), std::bit_cast<rasm_rhino_uuid>(previous)}); });
    }

    // --- [FACTORIES]

    auto OnFactoryAdded(const CRhRdkContentFactory& factory) -> void override {
        deliver(rasm_rhino_event_kind_factory_added, [&] { return factory_event(factory); });
    }

    auto OnAllFactoriesAdded() -> void override {
        deliver(rasm_rhino_event_kind_all_factories_added, [] { return Event{}; });
    }

    auto OnFactoryDeleting(const CRhRdkContentFactory& factory) -> void override {
        deliver(rasm_rhino_event_kind_factory_deleting, [&] { return factory_event(factory); });
    }

    auto OnFactoryDeleted(CRhRdkContent::Kinds deleted) -> void override {
        deliver(rasm_rhino_event_kind_factory_deleted,
            [&] { return content_kinds.encode(deleted).transform([](rasm_rhino_content_kind encoded) { return Event{.value = static_cast<std::uint32_t>(encoded)}; }); });
    }

    // --- [RENDERING]

    auto OnRenderingFinished(const IRhRdkRenderSession& session, bool success) -> void override {
        deliver(rasm_rhino_event_kind_rendering_finished,
            [&] { return Event{.id = std::bit_cast<rasm_rhino_uuid>(session.RenderSessionId()), .document = session.RhinoDocSerialNumber(), .flag = success}; });
    }

    auto OnRenderEngineStateChanged(bool busy) -> void override {
        deliver(rasm_rhino_event_kind_render_engine_state_changed, [busy] { return Event{.flag = busy}; });
    }

    auto OnCustomEvent(const UUID& code, void*) -> void override {
        const auto kind = code == uuidEventAsynchronousBakingCompleted ? std::optional{rasm_rhino_event_kind_asynchronous_baking_completed}
                          : code == uuidEventPostEffectParamChanged    ? std::optional{rasm_rhino_event_kind_post_effect_param_changed}
                                                                       : std::nullopt;
        std::ranges::for_each(kind, [this](rasm_rhino_event_kind raised) { deliver(raised, [] static { return Event{}; }); });
    }

    // --- [OBJECTS]

    auto TextureMappingTableEvent(const CRhRdkDocument& rdk_document, const ON_TextureMapping& mapping) -> void override {
        deliver(rasm_rhino_event_kind_texture_mapping_table_changed, [&] { return Event{.id = std::bit_cast<rasm_rhino_uuid>(mapping.Id()), .document = rdk_document.RhinoDocSerial()}; });
    }

    auto OnModifyObjectTextureMapping(const CRhRdkDocument& rdk_document, const CRhinoObject& object) -> void override {
        deliver(rasm_rhino_event_kind_object_texture_mapping_changed,
            [&] { return Event{.id = std::bit_cast<rasm_rhino_uuid>(object.Id()), .document = rdk_document.RhinoDocSerial(), .serial = object.RuntimeSerialNumber()}; });
    }

    auto OnUserDataTransformed(const CRhinoObject& obj) -> void override {
        deliver(rasm_rhino_event_kind_user_data_transformed, [&] { return decal_event(obj); });
    }

    auto OnCustomRenderMeshesChanged(const CRhRdkDocument& rdk_document, const CRhinoObject* object, eCRMChanged crmc) -> void override {
        deliver(rasm_rhino_event_kind_custom_render_meshes_changed, [&] {
            return render_mesh_changes.encode(crmc).transform([&](rasm_rhino_render_mesh_change encoded) {
                return Event{
                    .document = rdk_document.RhinoDocSerial(),
                    .serial = values::borrowed(object).transform([](const CRhinoObject& changed) { return changed.RuntimeSerialNumber(); }).value_or(0U),
                    .value = static_cast<std::uint32_t>(encoded)
                };
            });
        });
    }

    auto OnDecalAdded(const CRhinoObject& obj, const IRhRdkDecal& decal) -> void override {
        deliver(rasm_rhino_event_kind_decal_changed, [&] { return decal_event(obj, decal); });
    }

    auto OnDecalDeleted(const CRhinoObject& obj, RDK_DECAL_CRC old_decal_crc) -> void override {
        deliver(rasm_rhino_event_kind_decal_changed, [&] { return decal_event(obj, std::nullopt, old_decal_crc); });
    }

    auto OnDecalModified(const CRhinoObject& obj, const IRhRdkDecal& decal, RDK_DECAL_CRC old_decal_crc) -> void override {
        deliver(rasm_rhino_event_kind_decal_changed, [&] { return decal_event(obj, decal, old_decal_crc); });
    }

    // --- [LIFETIME]

    auto attach() -> std::expected<void, values::Rhino_error> override {
        Enable(true);
        return values::require(IsEnabled(), values::Rhino_error::declined);
    }

    auto detach() -> void override { Enable(false); }

    auto enable(bool) -> void override {}

private:
    struct Text_key {
        std::thread::id thread;
        std::array<std::byte, sizeof(ON_UUID)> instance;
        std::uint32_t document;
        rasm_rhino_content_text field;

        explicit Text_key(const CRhRdkContent& content, rasm_rhino_content_text text)
            : thread{std::this_thread::get_id()}, instance{std::bit_cast<decltype(instance)>(content.InstanceId())}, document{CRhinoDoc::RuntimeSerialNumber(content.DocumentAssoc())}, field{text} {}

        auto operator==(const Text_key&) const -> bool = default;
    };

    struct Prior_text {
        Text_key key;
        ON_wString text;
    };

    auto remember_text(const CRhRdkContent& content, rasm_rhino_content_text field, ON_wString (CRhRdkContent::*read)() const) -> void {
        values::contain([&] {
            auto held = interested(rasm_rhino_event_kind_content_text_changed) ? std::optional{Prior_text{.key = Text_key{content, field}, .text = std::invoke(read, content)}} : std::nullopt;
            std::ranges::for_each(held, [this](Prior_text& prior) { text_gate_.run([&] { prior_texts_.push_back(std::move(prior)); }); });
        });
    }

    auto take_text(const Text_key& key) -> std::optional<ON_wString> {
        return text_gate_.run([&] {
            const auto found = std::ranges::find_last(prior_texts_, key, &Prior_text::key);
            auto taken = found.empty() ? std::nullopt : std::optional{std::move(found.front().text)};
            prior_texts_.erase(found.begin(), std::ranges::next(found.begin(), 1, found.end()));
            return taken;
        });
    }

    auto changed_text(const CRhRdkContent& content, rasm_rhino_content_text field, ON_wString (CRhRdkContent::*read)() const) -> void {
        values::contain([&] {
            std::ranges::for_each(take_text(Text_key{content, field}), [&](const ON_wString& old) {
                deliver(rasm_rhino_event_kind_content_text_changed, [&] {
                    const auto current = std::invoke(read, content);
                    return old == current
                               ? std::nullopt
                               : std::optional{content_event(content, std::to_underlying(field)).with_texts({old.Array(), old.UnsignedLength()}, {current.Array(), current.UnsignedLength()})};
                });
            });
        });
    }

    values::Unfair_lock text_gate_;
    std::vector<Prior_text> prior_texts_;
};

constexpr auto render_window_events = values::Correspondence{
    values::Row{.encoded = rasm_rhino_event_kind_render_window_channel, .decoded = IRhRdkRenderWindow::IEventWatcher::Hints::Channel},
    values::Row{.encoded = rasm_rhino_event_kind_render_window_session_state, .decoded = IRhRdkRenderWindow::IEventWatcher::Hints::SessionState},
    values::Row{.encoded = rasm_rhino_event_kind_render_window_post_effect_progress, .decoded = IRhRdkRenderWindow::IEventWatcher::Hints::PostEffectProgress},
    values::Row{.encoded = rasm_rhino_event_kind_render_window_histogram, .decoded = IRhRdkRenderWindow::IEventWatcher::Hints::Histogram},
    values::Row{.encoded = rasm_rhino_event_kind_render_window_post_effect_on_off, .decoded = IRhRdkRenderWindow::IEventWatcher::Hints::PostEffectOnOff}
};

class Render_window_watcher final : public IRhRdkRenderWindow::IEventWatcher, public Watcher {
public:
    explicit Render_window_watcher(const ON_UUID& subject)
        : Watcher{render_window_kinds}, subject_{subject} {}

    auto OnRenderWindowEvent(Hints hint) -> void override {
        std::ranges::for_each(render_window_events.encode(hint),
            [this](rasm_rhino_event_kind kind) { deliver(kind, [this] { return Event{.id = std::bit_cast<rasm_rhino_uuid>(subject_), .document = document_.load(std::memory_order_relaxed)}; }); });
    }

    auto EVF(const wchar_t*, void*) -> void* override { return nullptr; }

    auto attach() -> std::expected<void, values::Rhino_error> override {
        return values::present(::RhRdkFindRenderWindow(subject_), values::Rhino_error::missing).transform([this](IRhRdkRenderWindow& window) {
            document_.store(values::borrowed(window.RenderSession()).transform(&IRhRdkRenderSession::RhinoDocSerialNumber).value_or(0U), std::memory_order_relaxed);
            window.RegisterEventWatcher(*this);
            registered_ = true;
        });
    }

    auto detach() -> void override {
        const auto window = std::exchange(registered_, false) ? values::borrowed(::RhRdkFindRenderWindow(subject_)) : std::nullopt;
        std::ranges::for_each(window, [this](IRhRdkRenderWindow& held) { held.UnregisterEventWatcher(*this); });
    }

    auto enable(bool) -> void override {}

private:
    ON_UUID subject_;
    std::atomic<std::uint32_t> document_{0U};
    bool registered_{false};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto rendering_watcher() -> std::unique_ptr<Watcher> { return std::make_unique<Rendering_watcher>(); }

auto render_window_watcher(const ON_UUID& subject) -> std::unique_ptr<Watcher> { return std::make_unique<Render_window_watcher>(subject); }

}
