#include "documents.h"

#include <algorithm>
#include <array>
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
#include <tuple>
#include <utility>
#include <vector>

#include <ankerl/unordered_dense.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "rhino/arguments.hxx"
#include "rhino/boundary.hxx"
#include "rhino/buffers.h"
#include "rhino/enumerations.hxx"
#include "rhino/errors.h"
#include "rhino/errors.hxx"
#include "rhino/geometry.hxx"
#include "rhino/identities.h"
#include "rhino/identities.hxx"
#include "rhino/registrations.hxx"
#include "rhino/text.hxx"
#include "rhino/threads.hxx"

#include "documents.hxx"

using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::each;
using data::outcomes::filled;
using data::outcomes::present;
using data::outcomes::require;

namespace rhino::document {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr ON_UUID snapshots_plug_in{.Data1 = 0x73B88F43U, .Data2 = 0xC32CU, .Data3 = 0x4306U, .Data4 = {0x93U, 0xB5U, 0x1DU, 0x00U, 0x82U, 0xFFU, 0xFEU, 0xE8U}};

constexpr auto write_states = values::Correspondence{
    values::Row{.encoded = rhino_write_state_idle, .decoded = CRhinoFileWriteOptions::kNotWriting},
    values::Row{.encoded = rhino_write_state_writing, .decoded = CRhinoFileWriteOptions::kWriteInProgress},
    values::Row{.encoded = rhino_write_state_succeeded, .decoded = CRhinoFileWriteOptions::kWriteSucceeded},
    values::Row{.encoded = rhino_write_state_failed, .decoded = CRhinoFileWriteOptions::kWriteFailed}
};

constexpr std::array write_settings{
    std::tuple{rhino_write_flags_textures, &CRhinoFileWriteOptions::IncludeTextures, &CRhinoFileWriteOptions::SetIncludeTextures},
    std::tuple{rhino_write_flags_temporary_file, &CRhinoFileWriteOptions::UseTemporaryFileAndRename, &CRhinoFileWriteOptions::SetUseTemporaryFileAndRename},
    std::tuple{rhino_write_flags_autosave, &CRhinoFileWriteOptions::IsAutosave, &CRhinoFileWriteOptions::SetIsAutosave},
    std::tuple{rhino_write_flags_compression, &CRhinoFileWriteOptions::UseCompression, &CRhinoFileWriteOptions::SetUseCompression},
    std::tuple{rhino_write_flags_notes, &CRhinoFileWriteOptions::IncludeNotes, &CRhinoFileWriteOptions::SetIncludeNotes},
    std::tuple{rhino_write_flags_reference_models, &CRhinoFileWriteOptions::IncludeReferenceModelInformation, &CRhinoFileWriteOptions::SetIncludeReferenceModelInformation},
    std::tuple{rhino_write_flags_selected_subobjects, &CRhinoFileWriteOptions::SelectedSubobjectFilter, &CRhinoFileWriteOptions::SetSelectedSubobjectFilter},
    std::tuple{rhino_write_flags_batch_mode, &CRhinoFileWriteOptions::UseBatchMode, &CRhinoFileWriteOptions::SetUseBatchMode},
    std::tuple{rhino_write_flags_allow_headless_ui, &CRhinoFileWriteOptions::AllowUserInterfaceWithHeadlessDocument, &CRhinoFileWriteOptions::SetAllowUserInterfaceWithHeadlessDocument}
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" rhino_status rhino_documents_read(rhino_documents* documents) noexcept {
    return values::boundary(borrowed(documents),
        values::main_thread_only([] static { return rhino_documents{.modeless = CRhinoDoc::ModelessUserInterfaceDocSerialNumber(), .target = CRhinoDoc::TargetDocSerialNumber()}; }));
}

extern "C" rhino_status rhino_document_close(uint32_t document) noexcept {
    return values::boundary(
        [=] { return values::document_of(document).and_then([=](const CRhinoDoc& held) { return require(held.IsClosing() || CRhinoDoc::CloseDocument(document), values::Rhino_error::declined); }); });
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
    const auto failure = options.WriteFailedReason();
    const auto stated = failure == CRhinoFileWriteOptions::kUserCanceled ? std::optional{rhino_write_state_canceled} : write_states.encode(options.WriteState());
    return build_from(
        [&](rhino_write_state state, rhino_text target, rhino_text reason) {
            return rhino_file_write{
                .file_type = std::bit_cast<rhino_uuid>(options.FileTypeId()),
                .path = target,
                .reason = reason,
                .destination = destination,
                .state = state,
                .file_type_index = options.FileTypeIndex(),
                .failure = failure,
                .autosave = autosave,
                .selected = selected,
                .batch = options.UseBatchMode(),
                .reserved = {}
            };
        },
        present(stated, values::Rhino_error::unsupported),
        texts.try_view(borrowed(located ? &path : nullptr)),
        texts.try_view(borrowed(options.WriteFailedReasonDescription())));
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
        const auto& [flag, read, write] = setting;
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
                return values::document_of(serial).transform([&](CRhinoDoc& doc) {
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
        const bool written = found.WriteFile(std::move(staged), actual);
        return require(written || actual.WriteState() == CRhinoFileWriteOptions::kWriteFailed || actual.WriteFailedReason() == CRhinoFileWriteOptions::kUserCanceled, values::Rhino_error::declined)
            .and_then([&] { return write_facts(actual, texts); });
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
                values::open_document(document));
        },
        borrowed(options));
}

extern "C" rhino_status rhino_document_file_write_read(uint32_t document, rhino_rows write) noexcept {
    return values::boundary(write, [document](values::Text_rows& texts) {
        return values::document_of(document)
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
            values::open_document(document));
    });
}

// --- [SNAPSHOTS]

namespace {

auto with_snapshot(const std::expected<std::reference_wrapper<CRhinoDoc>, values::Rhino_error>& document, const rhino_text& name, std::invocable<CRhinoDocProperties&, const ON_wString&> auto use) {
    return build_from(
        [&use](const ON_wString& title, CRhinoDoc& doc) {
            auto& properties = doc.Properties();
            return require(properties.SnapshotLookUp(title), values::Rhino_error::missing).and_then([&] { return std::invoke(use, properties, title); });
        },
        require(name.count != 0U, values::Rhino_error::invalid).and_then([&name] { return values::terminated_text(name); }),
        document);
}

auto with_client(const std::expected<std::reference_wrapper<CRhinoDoc>, values::Rhino_error>& document,
    const rhino_text& name,
    const rhino_uuid& client,
    std::invocable<CRhinoDocProperties&, const ON_wString&, const ON_UUID&> auto use) {
    return with_snapshot(document, name, [&](CRhinoDocProperties& properties, const ON_wString& title) {
        const auto id = std::bit_cast<ON_UUID>(client);
        ON_SimpleArray<ON_UUID> clients;
        return require(properties.SnapshotsClients(title, clients), values::Rhino_error::declined)
            .and_then([&] { return require(std::ranges::contains(clients, id), values::Rhino_error::missing); })
            .and_then([&] { return std::invoke(use, properties, title, id); });
    });
}

auto with_table(const std::expected<std::reference_wrapper<CRhinoDoc>, values::Rhino_error>& document, std::invocable<CRhinoPlugIn&, CRhinoDoc&> auto use) {
    return document.and_then([&use](CRhinoDoc& doc) {
        return present(CRhinoPlugIn::GetLoadedPlugIn(snapshots_plug_in), values::Rhino_error::missing)
            .and_then([](const CRhinoPlugInRecord& record) static { return present(record.PlugIn(), values::Rhino_error::missing); })
            .and_then([&](CRhinoPlugIn& keeper) { return std::invoke(use, keeper, doc); });
    });
}

auto with_written_table(std::uint32_t document, std::invocable<std::span<const std::uint8_t>> auto use) {
    return with_table(values::document_of(document), [&use](CRhinoPlugIn& keeper, CRhinoDoc& doc) {
        return values::with_archive([&](ON_BinaryArchive& archive) { return require(keeper.WriteDocument(doc, archive, CRhinoFileWriteOptions{}) != 0, values::Rhino_error::failed); }, use);
    });
}

}

extern "C" rhino_status rhino_snapshot_table_read(uint32_t document, rhino_rows text) noexcept {
    return values::boundary(text, [document] {
        return with_written_table(document, [](std::span<const std::uint8_t> written) static {
            ON_Read3dmBufferArchive archive{written.size(), written.data(), false, ON_BinaryArchive::CurrentArchiveVersion(), ON::Version()};
            ON_wString title;
            int version{};
            int major{};
            int minor{};
            std::size_t size{};
            return require(
                archive.ReadInt(&version) && archive.ReadString(title) && archive.BeginRead3dmChunk(TCODE_USER, &major, &minor) && archive.ReadInt(&version) && archive.ReadCompressedBufferSize(&size),
                values::Rhino_error::failed)
                .and_then([&] {
                    return filled(std::vector<std::uint8_t>(size), values::Rhino_error::failed, [&archive](std::vector<std::uint8_t>& read) {
                        bool damaged{};
                        return archive.ReadCompressedBuffer(read.size(), read.data(), &damaged) && !damaged && archive.EndRead3dmChunk();
                    });
                });
        });
    });
}

extern "C" rhino_status rhino_snapshot_view_read(uint32_t document, rhino_text name, ON_3dmView* view) noexcept {
    return values::boundary(
        [document, &name](ON_3dmView& target) {
            return with_snapshot(values::document_of(document), name, [&target](const CRhinoDocProperties& held, const ON_wString& title) {
                return require(held.SnapshotsGetView(title, target), values::Rhino_error::missing);
            });
        },
        borrowed(view));
}

extern "C" rhino_status rhino_snapshot_data_read(uint32_t document, rhino_text name, rhino_uuid client, rhino_rows bytes) noexcept {
    return values::boundary(
        [=](const rhino_rows& receiver) {
            const auto table = [&] { return with_written_table(document, [&receiver](std::span<const std::uint8_t> written) { return values::answer(receiver, written); }); };
            const auto data = [&](const CRhinoDocProperties& held, const ON_wString& title, const ON_UUID& id) {
                ON_Buffer buffer;
                return require(held.SnapshotsClientData(title, id, buffer), values::Rhino_error::declined)
                    .and_then([&buffer] {
                        return filled(std::vector<std::uint8_t>(buffer.Size()), values::Rhino_error::declined, [&buffer](std::vector<std::uint8_t>& read) {
                            return read.empty() || (buffer.SeekFromStart(0) && buffer.Read(read.size(), read.data()) == read.size());
                        });
                    })
                    .and_then([&receiver](const std::vector<std::uint8_t>& read) { return values::answer(receiver, read); });
            };
            return name.units == nullptr ? require(name.count == 0U, values::Rhino_error::invalid).and_then(table) : with_client(values::document_of(document), name, client, data);
        },
        values::receiver_of(bytes));
}

extern "C" rhino_status rhino_snapshot_data_write(uint32_t document, rhino_text name, rhino_uuid client, const uint8_t* _Nullable bytes, size_t count) noexcept {
    return values::boundary([=] {
        return values::elements_of(bytes, count).and_then([&](std::span<const std::uint8_t> stated) {
            const auto table = [stated](CRhinoPlugIn& keeper, CRhinoDoc& doc) {
                ON_Read3dmBufferArchive archive{stated.size(), stated.data(), false, ON_BinaryArchive::CurrentArchiveVersion(), ON::Version()};
                CRhinoFileReadOptions options;
                options.SetMode(CRhinoFileReadOptions::ModeFlag::OpenMode, true);
                return require(keeper.ReadDocument(doc, archive, options) != 0, values::Rhino_error::declined);
            };
            const auto data = [stated](CRhinoDocProperties& held, const ON_wString& title, const ON_UUID& id) {
                ON_Buffer buffer;
                return require(stated.empty() || buffer.Write(stated.size(), stated.data()) == stated.size(), values::Rhino_error::out_of_memory).and_then([&] {
                    return require(held.SnapshotsSetClientData(title, id, buffer), values::Rhino_error::declined);
                });
            };
            const auto found = values::open_document(document);
            return name.units == nullptr ? require(name.count == 0U && !stated.empty(), values::Rhino_error::invalid).and_then([&] { return with_table(found, table); })
                                         : with_client(found, name, client, data);
        });
    });
}

extern "C" rhino_status rhino_snapshot_client_partial_restore_set(uint32_t document, rhino_text name, rhino_uuid client, const bool* _Nullable partial, bool* held) noexcept {
    return values::boundary(borrowed(held), [=] {
        const auto found = partial == nullptr ? values::document_of(document) : values::open_document(document);
        return with_client(found, name, client, [&](CRhinoDocProperties& properties, const ON_wString& title, const ON_UUID& id) {
            return filled(partial != nullptr && *partial, values::Rhino_error::declined, [&](bool& enabled) {
                return partial == nullptr ? properties.SnapshotsIsClientEnabledForPartialRestore(title, id, enabled) : properties.SnapshotsEnableClientForPartialRestore(title, id, enabled);
            });
        });
    });
}

// --- [LEASES]

auto save_snapshot(std::uint32_t document) -> std::expected<values::Lease, values::Rhino_error> {
    const auto save = [](CRhinoDoc& doc) static {
        return filled(ON_nil_uuid, values::Rhino_error::declined, [&doc](ON_UUID& id) { return doc.Properties().SnapshotsTemporarySave(id) && !ON_UuidIsNil(id); });
    };
    return values::open_document(document).and_then(save).transform([document](const ON_UUID& id) {
        return values::Lease{
            .held = values::held_until([document, id] { return values::document_of(document).transform([id](CRhinoDoc& doc) { doc.Properties().SnapshotsDeleteTemporarySave(id); }); }),
            .restore = [document, id] {
                return values::open_document(document).and_then([id](CRhinoDoc& doc) { return require(doc.Properties().SnapshotsTemporaryRestore(id), values::Rhino_error::declined); });
            }
        };
    });
}

auto pause_history(std::uint32_t document) -> std::expected<values::Lease, values::Rhino_error> {
    [[clang::no_destroy]] static ankerl::unordered_dense::map<std::uint32_t, std::weak_ptr<const void>> pauses;
    const auto pause = [document](CRhinoHistoryManager& history) {
        const bool next = history.RecordNextCommand();
        const auto depth = history.RecordSettingStackCount();
        history.PushRecordSetting();
        return require(history.RecordSettingStackCount() > depth, values::Rhino_error::out_of_memory).transform([&] {
            const auto resume = [next](CRhinoHistoryManager& held) {
                held.PopRecordSetting();
                held.SetRecordNextCommand(next);
            };
            auto hold = values::held_until([document, resume] {
                pauses.erase(document);
                return values::document_of(document).transform([resume](CRhinoDoc& doc) { std::ranges::for_each(borrowed(RhinoHistoryManager(&doc)), resume); });
            });
            pauses.insert_or_assign(document, hold);
            history.EnableHistoryRecording(false);
            return hold;
        });
    };
    return values::open_document(document)
        .and_then([&](CRhinoDoc& doc) {
            const auto current = data::outcomes::find(pauses, document).transform(&std::weak_ptr<const void>::lock);
            return present(current, [&] { return present(RhinoHistoryManager(&doc), values::Rhino_error::missing).and_then(pause); });
        })
        .transform([](std::shared_ptr<const void> hold) static { return values::Lease{.held = std::move(hold)}; });
}

}
