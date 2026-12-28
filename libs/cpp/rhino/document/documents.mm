#include "documents.h"

#include <ankerl/unordered_dense.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <compare>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <type_traits>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/requirements.hpp"
#include "data/outcomes/traversal.hpp"
#include "documents.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/buffers.h"
#include "rhino/enumerations.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/geometry.hpp"
#include "rhino/identities.h"
#include "rhino/identities.hpp"
#include "rhino/text.hpp"
#include "rhino/threads.hpp"

using data::outcomes::all;
using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::each;
using data::outcomes::filled;
using data::outcomes::present;
using data::outcomes::require;

namespace rhino::document {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr ON_UUID snapshots_plug_in{0x73B88F43U, 0xC32CU, 0x4306U, {0x93U, 0xB5U, 0x1DU, 0x00U, 0x82U, 0xFFU, 0xFEU, 0xE8U}};

constexpr auto write_states = values::Correspondence{
    values::Row{.encoded = rhino_write_state_idle, .decoded = CRhinoFileWriteOptions::kNotWriting},
    values::Row{.encoded = rhino_write_state_writing, .decoded = CRhinoFileWriteOptions::kWriteInProgress},
    values::Row{.encoded = rhino_write_state_succeeded, .decoded = CRhinoFileWriteOptions::kWriteSucceeded},
    values::Row{.encoded = rhino_write_state_failed, .decoded = CRhinoFileWriteOptions::kWriteFailed}
};

constexpr std::array write_settings{
    values::Row{.encoded = rhino_write_flags_textures, .decoded = std::pair{&CRhinoFileWriteOptions::IncludeTextures, &CRhinoFileWriteOptions::SetIncludeTextures}},
    values::Row{.encoded = rhino_write_flags_temporary_file, .decoded = std::pair{&CRhinoFileWriteOptions::UseTemporaryFileAndRename, &CRhinoFileWriteOptions::SetUseTemporaryFileAndRename}},
    values::Row{.encoded = rhino_write_flags_autosave, .decoded = std::pair{&CRhinoFileWriteOptions::IsAutosave, &CRhinoFileWriteOptions::SetIsAutosave}},
    values::Row{.encoded = rhino_write_flags_compression, .decoded = std::pair{&CRhinoFileWriteOptions::UseCompression, &CRhinoFileWriteOptions::SetUseCompression}},
    values::Row{.encoded = rhino_write_flags_notes, .decoded = std::pair{&CRhinoFileWriteOptions::IncludeNotes, &CRhinoFileWriteOptions::SetIncludeNotes}},
    values::Row{
        .encoded = rhino_write_flags_reference_models, .decoded = std::pair{&CRhinoFileWriteOptions::IncludeReferenceModelInformation, &CRhinoFileWriteOptions::SetIncludeReferenceModelInformation}
    },
    values::Row{.encoded = rhino_write_flags_selected_subobjects, .decoded = std::pair{&CRhinoFileWriteOptions::SelectedSubobjectFilter, &CRhinoFileWriteOptions::SetSelectedSubobjectFilter}},
    values::Row{.encoded = rhino_write_flags_batch_mode, .decoded = std::pair{&CRhinoFileWriteOptions::UseBatchMode, &CRhinoFileWriteOptions::SetUseBatchMode}},
    values::Row{
        .encoded = rhino_write_flags_allow_headless_ui,
        .decoded = std::pair{&CRhinoFileWriteOptions::AllowUserInterfaceWithHeadlessDocument, &CRhinoFileWriteOptions::SetAllowUserInterfaceWithHeadlessDocument}
    }
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto document_at(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDoc>, values::Rhino_error> {
    return values::require_main_thread().and_then([serial] { return values::document_of(serial); });
}

auto object_at(const rhino_object& object) -> std::expected<std::reference_wrapper<const CRhinoObject>, values::Rhino_error> {
    return values::require_main_thread().and_then([&object] { return values::object_of(object); });
}

namespace {

auto live_document(std::uint32_t serial) -> std::optional<CRhinoDoc&> {
    return borrowed(CRhinoDoc::FromRuntimeSerialNumber(serial)).and_then([](CRhinoDoc& doc) static { return borrowed(doc.IsClosing() ? nullptr : &doc); });
}

}

extern "C" rhino_status rhino_documents_read(rhino_documents* documents) noexcept {
    return values::boundary(borrowed(documents), [] static {
        return values::require_main_thread().transform(
            [] static { return rhino_documents{.modeless = CRhinoDoc::ModelessUserInterfaceDocSerialNumber(), .target = CRhinoDoc::TargetDocSerialNumber()}; });
    });
}

extern "C" rhino_status rhino_document_close(uint32_t document) noexcept {
    return values::boundary(
        [=] { return document_at(document).and_then([=](const CRhinoDoc& held) { return require(held.IsClosing() || CRhinoDoc::CloseDocument(document), values::Rhino_error::declined); }); });
}

// --- [PAGES]

namespace {

auto sort_groups(CRhinoDoc& doc, std::span<const std::int32_t> order, std::int32_t& refused) -> std::expected<void, values::Rhino_error> {
    auto& table = doc.PageViewGroupTable();
    auto ranks = std::views::indices(order.size())
                 | std::views::transform([order](std::size_t position) { return std::pair{order[position], position}; })
                 | std::ranges::to<ankerl::unordered_dense::map<std::int32_t, std::size_t>>();
    return require(ranks.size() == order.size(), values::Rhino_error::invalid)
        .and_then(
            [&] { return each(order, [&table](std::int32_t index) { return require(table.PageViewGroupFromIndex(index, false) != nullptr, values::Rhino_error::missing); }, values::naming(refused)); })
        .transform([&] {
            const auto compare = [](const CRhinoPageViewGroup* left, const CRhinoPageViewGroup* right, void* context) static -> int {
                const auto key_of = [&held = *static_cast<const ankerl::unordered_dense::map<std::int32_t, std::size_t>*>(context)](const CRhinoPageViewGroup* group) {
                    const int index = group != nullptr ? group->Index() : -1;
                    const auto found = held.find(index);
                    return std::tuple{
                        found != held.end() ? found->second : held.size(),
                        group != nullptr && group->m_sort_index >= 0 ? std::int64_t{group->m_sort_index} : std::numeric_limits<std::int64_t>::max(),
                        index
                    };
                };
                const auto ordering = key_of(left) <=> key_of(right);
                return static_cast<int>(std::is_gt(ordering)) - static_cast<int>(std::is_lt(ordering));
            };
            table.Sort(compare, [](const CRhinoPageViewGroup* group, void*) static -> int { return group == nullptr || group->IsDeleted() ? 1 : 0; }, &ranks);
        });
}

}

extern "C" rhino_status rhino_page_view_groups_sort(uint32_t document, const int32_t* _Nullable indices, size_t count, int32_t* refused) noexcept {
    return values::boundary(
        [document, indices, count](std::int32_t& named) { return build_from(std::bind_back(sort_groups, std::ref(named)), document_at(document), values::elements_of(indices, count)); },
        values::cleared(refused, -1));
}

// --- [FILES]

namespace {

auto write_facts(const CRhinoFileWriteOptions& options, values::Text_rows& texts) -> std::expected<rhino_file_write, values::Rhino_error> {
    const bool selected = options.SelectedObjectFilter() || options.SelectedSubobjectFilter();
    const bool autosave = options.IsAutosave();
    const bool saves_document = !selected && (autosave ? options.FileTypeIs3dm() : options.FileTypeIsComplete3dm() && options.UpdateDocumentPath());
    const auto destination = options.ClipboardIsDestination()      ? rhino_write_destination_clipboard
                             : options.TemplateFileIsDestination() ? rhino_write_destination_template
                             : saves_document                      ? rhino_write_destination_document
                                                                   : rhino_write_destination_export;
    ON_wString path;
    const bool located = options.GetDestinationFileName(path) || options.GetFileName(path);
    const auto* const description = options.WriteFailedReasonDescription();
    const auto stated = options.WriteFailedReason() == CRhinoFileWriteOptions::kUserCanceled ? std::optional{rhino_write_state_canceled} : write_states.encode(options.WriteState());
    return present(stated, values::Rhino_error::unsupported).and_then([&](rhino_write_state state) {
        return build_from(
            [&](rhino_text target, rhino_text reason) {
                return rhino_file_write{
                    .file_type = std::bit_cast<rhino_uuid>(options.FileTypeId()),
                    .path = target,
                    .reason = reason,
                    .destination = destination,
                    .state = state,
                    .file_type_index = options.FileTypeIndex(),
                    .failure = options.WriteFailedReason(),
                    .autosave = autosave,
                    .selected = selected,
                    .batch = options.UseBatchMode(),
                    .reserved = {}
                };
            },
            texts.try_view(borrowed(located ? &path : nullptr)),
            texts.try_view(borrowed(description)));
    });
}

auto set_destination(CRhinoFileWriteOptions& options, const ON_wString& target) -> std::expected<void, values::Rhino_error> {
    return require(!target.IsEmpty(), values::Rhino_error::invalid).and_then([&] {
        ON_UUID format = ON_nil_uuid;
        unsigned int index{};
        const bool model = ON_FileSystemPath::FilePathHas3dmExtension(target.Array(), false);
        const bool supported = model || (CRhinoFileWriteOptions::GetFileTypeIdAndIndexFromFileName(target, format, index) && !ON_UuidIsNil(format));
        return require(supported, values::Rhino_error::unsupported).and_then([&] {
            return require(((model && options.FileTypeIs3dm()) || options.SetFileTypeIdAndIndex(format, index)) && options.SetFileName(target), values::Rhino_error::invalid);
        });
    });
}

auto write_file(const CRhinoFileWriteOptions& options, const ON_wString& target, rhino_write_flags stated, rhino_write_flags chosen, CRhinoDoc& found, values::Text_rows& texts)
    -> std::expected<rhino_file_write, values::Rhino_error> {
    auto& properties = found.Properties();
    CRhinoFileWriteOptions staged{options};
    properties.UpdateFileWriteOptionsFromIOSettings(staged);
    const auto apply = [&](const auto& setting) {
        const auto& [flag, access] = setting;
        const auto& [read, write] = access;
        const bool current = std::invoke(read, staged);
        const bool enabled = magic_enum::enum_flags_test(stated, flag) ? magic_enum::enum_flags_test(chosen, flag) : flag == rhino_write_flags_textures ? current : std::invoke(read, options);
        return require(enabled == current || std::invoke(write, staged, enabled), values::Rhino_error::invalid);
    };
    return set_destination(staged, target).and_then([&] { return each(write_settings, apply); }).and_then([&] {
        const auto previous = properties.IOSettings();
        const bool textures_changed = previous.SaveTextures() != staged.IncludeTextures();
        const bool compression_changed = previous.UseCompression() != staged.UseCompression();
        CRhinoFileWriteOptions restored;
        const auto restore = boost::scope::make_scope_exit([&, serial = found.RuntimeSerialNumber()] noexcept {
            values::contain([&] {
                std::ranges::for_each(live_document(serial), [&](CRhinoDoc& doc) {
                    auto& live = doc.Properties();
                    const auto current = live.IOSettings();
                    restored.SetIncludeTextures(textures_changed ? previous.SaveTextures() : current.SaveTextures());
                    restored.SetUseCompression(compression_changed ? previous.UseCompression() : current.UseCompression());
                    live.UpdateIOSettingsFromFileWriteOptions(restored);
                });
            });
        });
        properties.UpdateIOSettingsFromFileWriteOptions(staged);
        CRhinoFileWriteOptions actual;
        found.WriteFile(std::move(staged), actual);
        return write_facts(actual, texts);
    });
}

}

extern "C" rhino_status rhino_document_file_write(
    uint32_t document, const CRhinoFileWriteOptions* options, rhino_text path, rhino_write_flags stated, rhino_write_flags values, rhino_rows write) noexcept {
    return values::boundary(
        write,
        [=](values::Text_rows& texts, const CRhinoFileWriteOptions& asked) {
            return build_from([&](const ON_wString& target, rhino_write_flags given, rhino_write_flags chosen, CRhinoDoc& found) { return write_file(asked, target, given, chosen, found, texts); },
                values::terminated_text(path),
                values::flag_set_of(stated),
                values::flag_set_of(values),
                document_at(document));
        },
        borrowed(options));
}

extern "C" rhino_status rhino_document_file_write_read(uint32_t document, rhino_rows write) noexcept {
    return values::boundary(write, [document](values::Text_rows& texts) {
        return document_at(document)
            .and_then([](const CRhinoDoc& found) static { return present(found.WriteFileInProgress(), values::Rhino_error::missing); })
            .and_then([&texts](const CRhinoFileWriteOptions& options) { return write_facts(options, texts); });
    });
}

// --- [UNDO]

extern "C" rhino_status rhino_undo_records_cull(uint32_t document, uint32_t kept, size_t budget, rhino_undo_records* records) noexcept {
    return values::boundary(borrowed(records), [document, kept, budget] {
        return build_from(
            [budget](int floor, CRhinoDoc& found) {
                const auto before = found.UndoRecordCount();
                found.CullUndoRecords(floor, budget);
                const auto count = found.UndoRecordCount();
                return rhino_undo_records{
                    .bytes = found.UndoRecordMemorySize(), .count = static_cast<std::uint32_t>(std::max(0, count)), .culled = static_cast<std::uint32_t>(std::max(0, before - count))
                };
            },
            values::bounded_count<int>(kept),
            document_at(document));
    });
}

// --- [SNAPSHOTS]

namespace {

auto with_snapshot(std::uint32_t document, const rhino_text& name, std::invocable<CRhinoDocProperties&, const ON_wString&> auto use) {
    return build_from(
        [&use](const ON_wString& title, CRhinoDoc& doc) {
            auto& properties = doc.Properties();
            return require(properties.SnapshotLookUp(title), values::Rhino_error::missing).and_then([&] { return std::invoke(use, properties, title); });
        },
        require(name.count != 0U, values::Rhino_error::invalid).and_then([&name] { return values::terminated_text(name); }),
        document_at(document));
}

auto with_client(std::uint32_t document, const rhino_text& name, const ON_UUID& client, std::invocable<CRhinoDocProperties&, const ON_wString&> auto use) {
    return with_snapshot(document, name, [&](CRhinoDocProperties& properties, const ON_wString& title) {
        ON_SimpleArray<ON_UUID> clients;
        return require(properties.SnapshotsClients(title, clients), values::Rhino_error::declined)
            .and_then([&] { return require(std::ranges::contains(clients, client), values::Rhino_error::missing); })
            .and_then([&] { return std::invoke(use, properties, title); });
    });
}

auto with_table(std::uint32_t document, std::invocable<CRhinoPlugIn&, CRhinoDoc&> auto use) -> std::expected<void, values::Rhino_error> {
    return document_at(document).and_then([&use](CRhinoDoc& doc) {
        return present(CRhinoPlugIn::GetLoadedPlugIn(snapshots_plug_in), values::Rhino_error::missing)
            .and_then([](const CRhinoPlugInRecord& record) static { return present(record.PlugIn(), values::Rhino_error::missing); })
            .and_then([&](CRhinoPlugIn& keeper) { return std::invoke(use, keeper, doc); });
    });
}

auto with_written_table(std::uint32_t document, std::invocable<std::span<const std::uint8_t>> auto use) -> std::expected<void, values::Rhino_error> {
    return with_table(document, [&use](CRhinoPlugIn& keeper, CRhinoDoc& doc) {
        return values::with_archive([&](ON_BinaryArchive& archive) { return require(keeper.WriteDocument(doc, archive, CRhinoFileWriteOptions{}) != 0, values::Rhino_error::failed); }, use);
    });
}

}

extern "C" rhino_status rhino_snapshot_table_read(uint32_t document, rhino_rows text) noexcept {
    return values::boundary(
        [document](const rhino_rows& receiver) {
            return with_written_table(document, [&receiver](std::span<const std::uint8_t> written) {
                ON_Read3dmBufferArchive archive{written.size(), written.data(), false, ON_BinaryArchive::CurrentArchiveVersion(), ON::Version()};
                ON_wString title;
                int version{};
                int major{};
                int minor{};
                std::size_t size{};
                return require(archive.ReadInt(&version) && archive.ReadString(title) && archive.BeginRead3dmChunk(TCODE_USER, &major, &minor) && archive.ReadInt(&version)
                                   && archive.ReadCompressedBufferSize(&size),
                    values::Rhino_error::failed)
                    .and_then([&] {
                        return filled(std::vector<std::uint8_t>(size), values::Rhino_error::failed, [&archive](std::vector<std::uint8_t>& read) {
                            bool damaged{};
                            return archive.ReadCompressedBuffer(read.size(), read.data(), &damaged) && !damaged && archive.EndRead3dmChunk();
                        });
                    })
                    .and_then([&receiver](const std::vector<std::uint8_t>& read) { return values::answer(receiver, read); });
            });
        },
        values::receiver_of(text));
}

extern "C" rhino_status rhino_snapshot_view_read(uint32_t document, rhino_text name, ON_3dmView* view) noexcept {
    return values::boundary(
        [document, &name](ON_3dmView& target) {
            return with_snapshot(
                document, name, [&target](const CRhinoDocProperties& held, const ON_wString& title) { return require(held.SnapshotsGetView(title, target), values::Rhino_error::missing); });
        },
        borrowed(view));
}

extern "C" rhino_status rhino_snapshot_data_read(uint32_t document, rhino_text name, rhino_uuid client, rhino_rows bytes) noexcept {
    return values::boundary(
        [=](const rhino_rows& receiver) {
            const auto table = [&] { return with_written_table(document, [&receiver](std::span<const std::uint8_t> written) { return values::answer(receiver, written); }); };
            const auto data = [&] {
                const auto id = std::bit_cast<ON_UUID>(client);
                return with_client(document, name, id, [&](const CRhinoDocProperties& held, const ON_wString& title) {
                    ON_Buffer buffer;
                    return require(held.SnapshotsClientData(title, id, buffer), values::Rhino_error::declined)
                        .and_then([&buffer] {
                            return filled(std::vector<std::uint8_t>(buffer.Size()), values::Rhino_error::declined, [&buffer](std::vector<std::uint8_t>& read) {
                                return read.empty() || (buffer.SeekFromStart(0) && buffer.Read(read.size(), read.data()) == read.size());
                            });
                        })
                        .and_then([&receiver](const std::vector<std::uint8_t>& read) { return values::answer(receiver, read); });
                });
            };
            return name.units == nullptr ? table() : data();
        },
        values::receiver_of(bytes));
}

extern "C" rhino_status rhino_snapshot_data_write(uint32_t document, rhino_text name, rhino_uuid client, const uint8_t* _Nullable bytes, size_t count) noexcept {
    return values::boundary([=] {
        return values::elements_of(bytes, count).and_then([&](std::span<const std::uint8_t> stated) {
            const auto table = [&] {
                return require(!stated.empty(), values::Rhino_error::invalid).and_then([&] {
                    return with_table(document, [stated](CRhinoPlugIn& keeper, CRhinoDoc& doc) {
                        ON_Read3dmBufferArchive archive{stated.size(), stated.data(), false, ON_BinaryArchive::CurrentArchiveVersion(), ON::Version()};
                        CRhinoFileReadOptions options;
                        options.SetMode(CRhinoFileReadOptions::ModeFlag::OpenMode, true);
                        return require(keeper.ReadDocument(doc, archive, options) != 0, values::Rhino_error::declined);
                    });
                });
            };
            const auto data = [&] {
                ON_Buffer buffer;
                const auto id = std::bit_cast<ON_UUID>(client);
                return require(stated.empty() || buffer.Write(stated.size(), stated.data()) == stated.size(), values::Rhino_error::out_of_memory).and_then([&] {
                    return with_client(
                        document, name, id, [&](CRhinoDocProperties& held, const ON_wString& title) { return require(held.SnapshotsSetClientData(title, id, buffer), values::Rhino_error::declined); });
                });
            };
            return name.units == nullptr ? table() : data();
        });
    });
}

extern "C" rhino_status rhino_snapshot_client_partial_restore_set(uint32_t document, rhino_text name, rhino_uuid client, const bool* _Nullable partial, bool* held) noexcept {
    return values::boundary(borrowed(held), [=, id = std::bit_cast<ON_UUID>(client)] {
        return with_client(document, name, id, [&](CRhinoDocProperties& properties, const ON_wString& title) {
            return require(partial == nullptr || properties.SnapshotsEnableClientForPartialRestore(title, id, *partial), values::Rhino_error::declined).transform([&] {
                bool enabled{};
                properties.SnapshotsIsClientEnabledForPartialRestore(title, id, enabled);
                return enabled;
            });
        });
    });
}

// --- [LEASES]

namespace {

auto open_document(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDoc>, values::Rhino_error> {
    return values::require_main_thread().and_then([serial] { return present(live_document(serial), values::Rhino_error::missing); });
}

auto held_until_released(std::uint32_t document, std::invocable<CRhinoDoc&> auto end) -> std::shared_ptr<const void> {
    const auto leave = [document, end] noexcept { values::contain([&] { std::ranges::for_each(live_document(document), end); }); };
    return std::make_shared<const boost::scope::scope_exit<std::remove_const_t<decltype(leave)>>>(leave);
}

}

auto Leases::save_snapshot(std::uint32_t document) -> std::expected<rhino_handle, values::Rhino_error> {
    return open_document(document)
        .and_then(
            [](CRhinoDoc& doc) static { return filled(ON_nil_uuid, values::Rhino_error::declined, [&doc](ON_UUID& id) { return doc.Properties().SnapshotsTemporarySave(id) && !ON_UuidIsNil(id); }); })
        .and_then([this, document](const ON_UUID& id) {
            return leases_.emplace(Lease{.document = document, .snapshot = id, .hold = held_until_released(document, [id](CRhinoDoc& doc) { doc.Properties().SnapshotsDeleteTemporarySave(id); })});
        });
}

auto Leases::restore_snapshot(rhino_handle handle) const -> std::expected<void, values::Rhino_error> {
    return values::require_main_thread().and_then([this, handle] { return leases_.copy(handle); }).and_then([](const Lease& lease) static {
        return build_from([](const ON_UUID& id, CRhinoDoc& doc) static { return require(doc.Properties().SnapshotsTemporaryRestore(id), values::Rhino_error::declined); },
            present(lease.snapshot, values::Rhino_error::mismatched),
            open_document(lease.document));
    });
}

auto Leases::pause_history(std::uint32_t document) -> std::expected<rhino_handle, values::Rhino_error> {
    [[clang::no_destroy]] static ankerl::unordered_dense::map<std::uint32_t, std::weak_ptr<const void>> pauses;
    const auto pause = [document](CRhinoHistoryManager& history) {
        const bool next = history.RecordNextCommand();
        const auto depth = history.RecordSettingStackCount();
        history.PushRecordSetting();
        return require(history.RecordSettingStackCount() > depth, values::Rhino_error::out_of_memory).transform([&] {
            auto hold = held_until_released(document, [next](CRhinoDoc& doc) {
                std::ranges::for_each(borrowed(RhinoHistoryManager(&doc)), [next](CRhinoHistoryManager& held) {
                    held.PopRecordSetting();
                    held.SetRecordNextCommand(next);
                });
            });
            pauses.insert_or_assign(document, hold);
            history.EnableHistoryRecording(false);
            return hold;
        });
    };
    return open_document(document)
        .and_then([&](CRhinoDoc& doc) {
            std::erase_if(pauses, [](const auto& row) static { return row.second.expired(); });
            const auto found = pauses.find(document);
            return found == pauses.end() ? present(RhinoHistoryManager(&doc), values::Rhino_error::missing).and_then(pause)
                                         : std::expected<std::shared_ptr<const void>, values::Rhino_error>{found->second.lock()};
        })
        .and_then([this, document](std::shared_ptr<const void> hold) { return leases_.emplace(Lease{.document = document, .snapshot = std::nullopt, .hold = std::move(hold)}); });
}

auto Leases::release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> {
    return all(values::require_main_thread().and_then([this, handle] { return leases_.take(handle); }));
}

}
