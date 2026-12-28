#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <compare>
#include <concepts>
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

#include "data/outcomes/borrowed.hpp"
#include "events.h"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/callbacks.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/errors.hpp"
#include "rhino/events.h"
#include "rhino/identities.h"
#include "rhino/identities.hpp"
#include "rhino/render/sessions.hpp"
#include "watchers.hpp"

using data::outcomes::borrowed;

namespace rhino::events {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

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

constexpr auto content_texts = values::Correspondence{
    values::Row{.encoded = rhino_content_text_name, .decoded = &CRhRdkContent::InstanceName},
    values::Row{.encoded = rhino_content_text_notes, .decoded = &CRhRdkContent::Notes},
    values::Row{.encoded = rhino_content_text_tags, .decoded = &CRhRdkContent::Tags}
};

constexpr auto render_window_events = values::Correspondence{
    values::Row{.encoded = rhino_event_flags_render_window_channel, .decoded = IRhRdkRenderWindow::IEventWatcher::Hints::Channel},
    values::Row{.encoded = rhino_event_flags_render_window_session_state, .decoded = IRhRdkRenderWindow::IEventWatcher::Hints::SessionState},
    values::Row{.encoded = rhino_event_flags_render_window_post_effect_progress, .decoded = IRhRdkRenderWindow::IEventWatcher::Hints::PostEffectProgress},
    values::Row{.encoded = rhino_event_flags_render_window_histogram, .decoded = IRhRdkRenderWindow::IEventWatcher::Hints::Histogram},
    values::Row{.encoded = rhino_event_flags_render_window_post_effect_on_off, .decoded = IRhRdkRenderWindow::IEventWatcher::Hints::PostEffectOnOff}
};

// --- [TYPES] ---------------------------------------------------------------------------

auto contents_of(const CRhRdkContentArray& contents [[clang::lifetimebound]]) {
    return std::span{contents} | std::views::transform([](const CRhRdkContent* content) static { return borrowed(content); }) | std::views::join;
}

auto decal_event(const CRhinoObject& object, std::optional<const IRhRdkDecal&> decal = std::nullopt, RDK_DECAL_CRC previous = 0U) -> Event {
    return {.data = rhino_object_event{.object = revision_of(object), .decal = decal.transform(&IRhRdkDecal::CRC).value_or(0U), .previous_decal = previous}, .document = Document_origin::from(object)};
}

auto document_of(const CRhRdkDocument& document) -> Document_origin {
    const auto live = borrowed(document.RhinoDoc());
    return live ? Document_origin::from(*live) : Document_origin::from(document.RhinoDocSerial());
}

auto content_id(const CRhRdkContent& content) -> rhino_uuid { return std::bit_cast<rhino_uuid>(content.InstanceId()); }

auto ids_of(const CRhRdkContentArray& contents) -> std::vector<rhino_uuid> { return contents_of(contents) | std::views::transform(content_id) | std::ranges::to<std::vector>(); }

auto content_event(const CRhRdkContent& content, rhino_content_event change = {}, Event_text text = {}) -> Event {
    change.content = content_id(content);
    return {.data = Event_content{.content = change, .text = std::move(text)}, .document = Document_origin::from(borrowed<const CRhinoDoc>(content.DocumentAssoc()))};
}

auto selection_event(const CRhRdkContentArray& selected, const CRhRdkContentArray& editable, const UUID& editor) -> Event {
    std::optional<Document_origin> document;
    std::ranges::for_each(std::array{contents_of(selected), contents_of(editable)} | std::views::join, [&document](const CRhRdkContent& content) {
        const auto origin = Document_origin::from(borrowed<const CRhinoDoc>(content.DocumentAssoc()));
        document = document.transform([origin](Document_origin held) { return held.combined_with(origin); }).value_or(origin);
    });
    Event_contents contents{.contents = ids_of(selected), .editable = ids_of(editable), .editor = std::bit_cast<rhino_uuid>(editor)};
    return {.data = std::move(contents), .document = document.value_or(Document_origin{})};
}

auto filter_event(const CRhRdkDocument& rdk_document, const CRhRdkUuidCollection& excluded) -> Event {
    CRhRdkUuidCollection walked{excluded};
    walked.ResetIterator();
    const auto count = values::bounded_count<std::size_t>(walked.Count()).value_or(0UZ);
    Event_contents filter{};
    filter.excluded_engines.reserve(count);
    std::ranges::for_each(std::views::indices(count), [&](std::size_t) {
        UUID id{};
        filter.excluded_engines.append_range(walked.Next(id) ? std::optional{std::bit_cast<rhino_uuid>(id)} : std::nullopt);
    });
    return {.data = std::move(filter), .document = document_of(rdk_document)};
}

auto factory_event(const CRhRdkContentFactory& factory) -> Event {
    return {
        .data = Event_content{.content = {.content_type = std::bit_cast<rhino_uuid>(factory.ContentTypeId()), .kind = render::content_kinds.encode(factory.Kind()).value_or(rhino_content_kind_unset)}}
    };
}

class Rendering_watcher final : public CRhRdkEventWatcher, public Watcher {
public:
    Rendering_watcher()
        : CRhRdkEventWatcher{false} {}

    using CRhRdkEventWatcher::OnContentListClearing;

    // --- [DOCUMENTS]

    auto OnLazyTimer() -> void override {
        deliver(rhino_event_flags_lazy_timer, [] { return Event{}; });
    }

    auto OnRenderingSettingsChanged(const CRhRdkDocument& rdk_document, rendering_info info, const void*) -> void override {
        deliver(rhino_event_flags_rendering_settings_changed, [&] {
            return rendering_infos.encode(info).transform([&](rhino_rendering_info encoded) { return Event{.data = rhino_document_event{.setting = encoded}, .document = document_of(rdk_document)}; });
        });
    }

    auto OnPostEffectSettingsChanged(const CRhRdkDocument& rdk_document, const void*) -> void override {
        deliver(rhino_event_flags_post_effect_settings_changed, [&] { return Event{.document = document_of(rdk_document)}; });
    }

    auto OnRhinoSettingsChanged(const CRhRdkDocument& rdk_document) -> void override {
        deliver(rhino_event_flags_rhino_settings_changed, [&] { return Event{.document = document_of(rdk_document)}; });
    }

    auto OnDisplayUpdateBegin() -> void override {
        deliver(rhino_event_flags_display_update_begin, [] { return Event{}; });
    }

    auto OnDisplayUpdateEnded() -> void override {
        deliver(rhino_event_flags_display_update_ended, [] { return Event{}; });
    }

    // --- [CONTENTS]

    auto OnContentRenaming(const CRhRdkContent& content) -> void override { remember_text<rhino_content_text_name>(content); }

    auto OnContentRenamed(const CRhRdkContent& content) -> void override { changed_text<rhino_content_text_name>(content); }

    auto OnContentNotesChanging(const CRhRdkContent& content) -> void override { remember_text<rhino_content_text_notes>(content); }

    auto OnContentNotesChanged(const CRhRdkContent& content) -> void override { changed_text<rhino_content_text_notes>(content); }

    auto OnContentTagsChanging(const CRhRdkContent& content) -> void override { remember_text<rhino_content_text_tags>(content); }

    auto OnContentTagsChanged(const CRhRdkContent& content) -> void override { changed_text<rhino_content_text_tags>(content); }

    auto OnContentDetaching(const CRhRdkDocument&, const CRhRdkContent& content, DetachReason) -> void override { forget_content(content); }

    auto OnContentDetached(const CRhRdkDocument&, const CRhRdkContent& content, DetachReason) -> void override { forget_content(content); }

    auto OnContentListClearing(const CRhRdkDocument& rdk_document, const IRhRdkContentList&) -> void override {
        protect([&] { prior_texts_->erase_document(rdk_document.RhinoDocSerial()); });
    }

    auto OnContentSelection(const CRhRdkContentArray& selected, const CRhRdkContentArray& editable, const UUID& editor) -> void override {
        deliver(rhino_event_flags_content_selection, [&] { return selection_event(selected, editable, editor); });
    }

    auto OnContentAutoDeletion(const CRhRdkDocument& rdk_document, const CRhRdkContent& content, AutoDeletionStateChange change) -> void override {
        deliver(rhino_event_flags_content_auto_deletion, [&] {
            return Event{
                .data = Event_content{.content = {.content = content_id(content), .entering = change == CRhRdkEventWatcher::AutoDeletionStateChange::Enter}}, .document = document_of(rdk_document)
            };
        });
    }

    auto OnContentAddedByUser(const CRhRdkDocument& rdk_document, const CRhRdkContentArray& added, bool name_loaded) -> void override {
        deliver(rhino_event_flags_content_added_by_user, [&] { return Event{.data = Event_contents{.contents = ids_of(added), .name_loaded = name_loaded}, .document = document_of(rdk_document)}; });
    }

    auto OnContentFilterChanged(const CRhRdkDocument& rdk_document, const CRhRdkUuidCollection& excluded) -> void override {
        deliver(rhino_event_flags_content_filter_changed, [&] { return filter_event(rdk_document, excluded); });
    }

    auto OnContentBlossomBegin(const CRhRdkBasicMaterial& material) -> void override {
        deliver(rhino_event_flags_content_blossom_begin, [&] { return content_event(material); });
    }

    auto OnContentBlossomEnd(const CRhRdkBasicMaterial* blossom) -> void override {
        deliver(rhino_event_flags_content_blossom_end,
            [&] { return borrowed(blossom).transform([](const CRhRdkBasicMaterial& material) static { return content_event(material); }).value_or(Event{.data = Event_content{}}); });
    }

    auto OnContentGroupIdChanged(const CRhRdkContent& content, const UUID& group, const UUID& previous) -> void override {
        deliver(rhino_event_flags_content_group_id_changed, [&] { return content_event(content, {.group = std::bit_cast<rhino_uuid>(group), .previous_group = std::bit_cast<rhino_uuid>(previous)}); });
    }

    // --- [FACTORIES]

    auto OnFactoryAdded(const CRhRdkContentFactory& factory) -> void override {
        deliver(rhino_event_flags_factory_added, [&] { return factory_event(factory); });
    }

    auto OnAllFactoriesAdded() -> void override {
        deliver(rhino_event_flags_all_factories_added, [] { return Event{}; });
    }

    auto OnFactoryDeleting(const CRhRdkContentFactory& factory) -> void override {
        deliver(rhino_event_flags_factory_deleting, [&] { return factory_event(factory); });
    }

    auto OnFactoryDeleted(CRhRdkContent::Kinds deleted) -> void override {
        deliver(rhino_event_flags_factory_deleted,
            [&] { return render::content_kinds.encode(deleted).transform([](rhino_content_kind encoded) { return Event{.data = Event_content{.content = {.kind = encoded}}}; }); });
    }

    // --- [RENDERING]

    auto OnRenderingFinished(const IRhRdkRenderSession& session, bool success) -> void override {
        deliver(rhino_event_flags_rendering_finished, [&] {
            return Event{
                .data = rhino_render_event{.session = std::bit_cast<rhino_uuid>(session.RenderSessionId()), .succeeded = success}, .document = Document_origin::from(session.RhinoDocSerialNumber())
            };
        });
    }

    auto OnRenderEngineStateChanged(bool busy) -> void override {
        deliver(rhino_event_flags_render_engine_state_changed, [busy] { return Event{.data = rhino_render_event{.busy = busy}}; });
    }

    auto OnRenderWindowCloned(const UUID& original, const UUID& clone) -> void override {
        deliver(rhino_event_flags_render_window_cloned, [&] { return Event{.data = rhino_render_event{.session = std::bit_cast<rhino_uuid>(original), .clone = std::bit_cast<rhino_uuid>(clone)}}; });
    }

    auto OnCustomEvent(const UUID& code, void*) -> void override {
        const auto kind = code == uuidEventAsynchronousBakingCompleted ? std::optional{rhino_event_flags_asynchronous_baking_completed}
                          : code == uuidEventPostEffectParamChanged    ? std::optional{rhino_event_flags_post_effect_param_changed}
                                                                       : std::nullopt;
        std::ranges::for_each(kind, [this](rhino_event_flags event) { deliver(event, [] static { return Event{}; }); });
    }

    // --- [OBJECTS]

    auto TextureMappingTableEvent(const CRhRdkDocument& rdk_document, const ON_TextureMapping& mapping) -> void override {
        deliver(rhino_event_flags_texture_mapping_table_changed, [&] { return Event{.data = std::bit_cast<rhino_uuid>(mapping.Id()), .document = document_of(rdk_document)}; });
    }

    auto OnModifyObjectTextureMapping(const CRhRdkDocument& rdk_document, const CRhinoObject& object) -> void override {
        deliver(rhino_event_flags_object_texture_mapping_changed, [&] { return Event{.data = rhino_object_event{.object = revision_of(object)}, .document = document_of(rdk_document)}; });
    }

    auto OnUserDataTransformed(const CRhinoObject& obj) -> void override {
        deliver(rhino_event_flags_user_data_transformed, [&] { return Event{.data = rhino_object_event{.object = revision_of(obj)}, .document = Document_origin::from(obj)}; });
    }

    auto OnCustomRenderMeshesChanged(const CRhRdkDocument& rdk_document, const CRhinoObject* object, eCRMChanged crmc) -> void override {
        deliver(rhino_event_flags_custom_render_meshes_changed, [&] {
            return render_mesh_changes.encode(crmc).transform([&](rhino_render_mesh_change encoded) {
                return Event{
                    .data = rhino_object_event{.object = borrowed(object).transform(revision_of).value_or(rhino_object_revision{}), .render_meshes = encoded}, .document = document_of(rdk_document)
                };
            });
        });
    }

    auto OnDecalAdded(const CRhinoObject& obj, const IRhRdkDecal& decal) -> void override {
        deliver(rhino_event_flags_decal_changed, [&] { return decal_event(obj, decal); });
    }

    auto OnDecalDeleted(const CRhinoObject& obj, RDK_DECAL_CRC old_decal_crc) -> void override {
        deliver(rhino_event_flags_decal_changed, [&] { return decal_event(obj, std::nullopt, old_decal_crc); });
    }

    auto OnDecalModified(const CRhinoObject& obj, const IRhRdkDecal& decal, RDK_DECAL_CRC old_decal_crc) -> void override {
        deliver(rhino_event_flags_decal_changed, [&] { return decal_event(obj, decal, old_decal_crc); });
    }

private:
    struct Text_key {
        std::array<std::byte, sizeof(ON_UUID)> identity;
        std::uintptr_t address;
        std::thread::id thread;
        std::uint32_t document;
        rhino_content_text field;

        Text_key(const CRhRdkContent& content, rhino_content_text selected)
            : identity{std::bit_cast<decltype(identity)>(content.InstanceId())},
              address{address_of(content)},
              thread{std::this_thread::get_id()},
              document{CRhinoDoc::RuntimeSerialNumber(content.DocumentAssoc())},
              field{selected} {}

        auto operator<=>(const Text_key&) const -> std::strong_ordering = default;
    };

    struct Prior_texts {
        std::multimap<Text_key, ON_wString> entries{};
        std::uint64_t generation{};
        values::Unfair_lock gate{};

        auto take(const Text_key& key) -> std::optional<ON_wString> {
            return gate.run([&] -> std::optional<ON_wString> {
                const auto [first, last] = entries.equal_range(key);
                return first == last ? std::nullopt : std::optional{std::move(entries.extract(std::prev(last)).mapped())};
            });
        }

        auto take_all() noexcept -> std::multimap<Text_key, ON_wString> {
            return gate.run([this] noexcept {
                ++generation;
                return std::exchange(entries, {});
            });
        }

        auto erase(auto matches) -> void {
            gate.run([&] { std::erase_if(entries, [&matches](const auto& entry) { return std::invoke(matches, entry.first); }); });
        }

        auto erase_document(std::uint32_t document) -> void {
            erase([document](const Text_key& key) { return key.document == document; });
        }
    };

    static auto address_of(const CRhRdkContent& content) noexcept -> std::uintptr_t { return std::bit_cast<std::uintptr_t>(std::addressof(content)); }

    auto unobserved(std::uint64_t kinds) noexcept -> void override {
        const bool stopped = (kinds & rhino_event_flags_content_text_changed) != 0U;
        const auto discarded = stopped ? prior_texts_->take_all() : std::multimap<Text_key, ON_wString>{};
    }

    auto attach() -> std::expected<void, values::Rhino_error> override {
        return render::require_rdk(values::Rhino_error::declined)
            .and_then([this] { return on_close_document([texts = prior_texts_](CRhinoDoc& doc) { texts->erase_document(doc.RuntimeSerialNumber()); }); })
            .and_then([this](Close_listener listener) {
                auto rollback = boost::scope::make_scope_exit([this] noexcept { values::contain([this] { Enable(false); }); });
                Enable(true);
                return values::require(IsEnabled(), values::Rhino_error::declined).transform([&] {
                    keep();
                    close_listener_ = std::move(listener);
                    rollback.set_active(false);
                });
            });
    }

    auto forget_content(const CRhRdkContent& content) -> void {
        protect([&] { prior_texts_->erase([address = address_of(content)](const Text_key& key) { return key.address == address; }); });
    }

    template <rhino_content_text Field>
    auto remember_text(const CRhRdkContent& content) -> void {
        protect([&] {
            constexpr auto read = *content_texts.decode(Field);
            const auto generation = prior_texts_->gate.run([this] noexcept { return interested(rhino_event_flags_content_text_changed) ? std::optional{prior_texts_->generation} : std::nullopt; });
            std::ranges::for_each(generation, [&](std::uint64_t started) {
                std::multimap<Text_key, ON_wString> staged{};
                staged.emplace(Text_key{content, Field}, std::invoke(read, content));
                prior_texts_->gate.run([&] {
                    const bool current = prior_texts_->generation == started && interested(rhino_event_flags_content_text_changed);
                    prior_texts_->entries.insert(current ? staged.extract(staged.begin()) : decltype(staged)::node_type{});
                });
            });
        });
    }

    template <rhino_content_text Field>
    auto changed_text(const CRhRdkContent& content) -> void {
        deliver(rhino_event_flags_content_text_changed, [&] {
            return prior_texts_->take(Text_key{content, Field}).and_then([&](const ON_wString& old) {
                constexpr auto read = *content_texts.decode(Field);
                const auto current = std::invoke(read, content);
                auto text = old == current ? std::nullopt : Event_text::from(old, current);
                return std::move(text).transform([&](Event_text&& encoded) { return content_event(content, {.text = Field}, std::move(encoded)); });
            });
        });
    }

    std::shared_ptr<Prior_texts> prior_texts_{std::make_shared<Prior_texts>()};
    Close_listener close_listener_{};
};

class Render_window_watcher final : public IRhRdkRenderWindow::IEventWatcher, public Watcher {
public:
    explicit Render_window_watcher(const ON_UUID& subject)
        : subject_{subject} {}

    auto OnRenderWindowEvent(Hints hint) -> void override {
        std::ranges::for_each(render_window_events.encode(hint), [this](rhino_event_flags kind) {
            deliver(kind, [this] { return Event{.data = rhino_render_event{.session = std::bit_cast<rhino_uuid>(subject_)}, .document = document_.load(std::memory_order_acquire)}; });
        });
    }

    auto EVF(const wchar_t*, void*) -> void* override { return nullptr; }

    auto open() -> std::expected<void, values::Rhino_error> { return attached() ? values::require(find_window().has_value(), values::Rhino_error::missing) : ensure_attached(); }

private:
    auto find_window() const -> std::optional<IRhRdkRenderWindow&> {
        const auto window = borrowed(::RhRdkFindRenderWindow(subject_));
        return window && window->RenderSessionId() == subject_ ? window : std::nullopt;
    }

    auto attach() -> std::expected<void, values::Rhino_error> override {
        return values::present(find_window(), values::Rhino_error::missing).transform([this](IRhRdkRenderWindow& window) {
            const auto serial = borrowed(window.RenderSession()).transform(&IRhRdkRenderSession::RhinoDocSerialNumber).value_or(CRhinoDoc::NullRuntimeSerialNumber);
            document_.store(Document_origin::from(serial), std::memory_order_release);
            window.RegisterEventWatcher(*this);
        });
    }

    auto detach() noexcept -> void override {
        values::contain([this] {
            const auto window = attached() && RhRdkIsAvailable() ? find_window() : std::nullopt;
            std::ranges::for_each(window, [this](IRhRdkRenderWindow& held) { held.UnregisterEventWatcher(*this); });
        });
    }

    const ON_UUID subject_;
    std::atomic<Document_origin> document_{};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto rendering_watcher() -> std::shared_ptr<Watcher> { return Watcher::shared<Rendering_watcher>(); }

auto render_window_watcher(const ON_UUID& subject) -> std::expected<std::shared_ptr<Watcher>, values::Rhino_error> {
    return render::require_rdk(values::Rhino_error::missing).and_then([&] {
        auto watcher = Watcher::shared<Render_window_watcher>(subject);
        return watcher->open().transform([&] -> std::shared_ptr<Watcher> { return std::move(watcher); });
    });
}

}
