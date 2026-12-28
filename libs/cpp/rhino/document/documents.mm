#include "documents.h"

#include <ankerl/unordered_dense.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <tuple>
#include <utility>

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
#include "rhino/identities.h"
#include "rhino/identities.hpp"
#include "rhino/text.hpp"
#include "rhino/threads.hpp"

using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::each;
using data::outcomes::present;
using data::outcomes::require;

namespace rhino::document {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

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

auto is_editable(const CRhinoObject& object) -> bool { return !object.IsReference() && object.IsNormal(); }

auto is_grip_replaceable(const CRhinoObject& object) -> bool { return object.GripsOn() == 0 || object.DocumentRuntimeSerialNumber() == CRhinoDoc::ModelessUserInterfaceDocSerialNumber(); }

auto replacement_control(const ON_MorphControl& shape, std::optional<const ON_MorphControl&> previous) -> ON_MorphControl {
    ON_MorphControl replacement{shape};
    replacement.m_captive_id = previous ? previous->m_captive_id : ON_UuidList{};
    return replacement;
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
                auto open = borrowed(CRhinoDoc::FromRuntimeSerialNumber(serial)) | std::views::filter([](const CRhinoDoc& doc) static { return !doc.IsClosing(); });
                std::ranges::for_each(open, [&](CRhinoDoc& doc) {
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
        [=](const CRhinoFileWriteOptions& asked, const rhino_rows& receiver) {
            values::Text_rows texts;
            return build_from([&](const ON_wString& target, rhino_write_flags given, rhino_write_flags chosen, CRhinoDoc& found) { return write_file(asked, target, given, chosen, found, texts); },
                values::terminated_text(path),
                values::flag_set_of(stated),
                values::flag_set_of(values),
                document_at(document))
                .transform([&receiver](const rhino_file_write& written) { values::deliver(receiver, std::views::single(written)); });
        },
        borrowed(options),
        values::receiver_of(write));
}

extern "C" rhino_status rhino_document_file_write_read(uint32_t document, rhino_rows write) noexcept {
    return values::boundary(
        [document](const rhino_rows& receiver) {
            values::Text_rows texts;
            return document_at(document)
                .and_then([](const CRhinoDoc& found) static { return present(found.WriteFileInProgress(), values::Rhino_error::missing); })
                .and_then([&texts](const CRhinoFileWriteOptions& options) { return write_facts(options, texts); })
                .transform([&receiver](const rhino_file_write& facts) { values::deliver(receiver, std::views::single(facts)); });
        },
        values::receiver_of(write));
}

// --- [UNDO]

namespace {

auto undo_records_of(const CRhinoDoc& doc, int before) -> rhino_undo_records {
    const auto count = doc.UndoRecordCount();
    return {.bytes = doc.UndoRecordMemorySize(), .count = static_cast<std::uint32_t>(std::max(0, count)), .culled = static_cast<std::uint32_t>(std::max(0, before - count))};
}

}

extern "C" rhino_status rhino_undo_records_read(uint32_t document, rhino_undo_records* records) noexcept {
    return values::boundary(borrowed(records), [document] { return document_at(document).transform([](const CRhinoDoc& found) static { return undo_records_of(found, found.UndoRecordCount()); }); });
}

extern "C" rhino_status rhino_undo_records_cull(uint32_t document, uint32_t kept, size_t budget, rhino_undo_records* records) noexcept {
    return values::boundary(borrowed(records), [document, kept, budget] {
        return build_from(
            [budget](int floor, CRhinoDoc& found) {
                const auto before = found.UndoRecordCount();
                found.CullUndoRecords(floor, budget);
                return undo_records_of(found, before);
            },
            values::bounded_count<int>(kept),
            document_at(document));
    });
}

}
