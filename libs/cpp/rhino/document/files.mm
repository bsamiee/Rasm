#include "rhino/document/files.h"

#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <array>
#include <bit>
#include <cstdint>
#include <expected>
#include <functional>
#include <ranges>
#include <string_view>
#include <utility>

#include "rhino/document/holds.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"

namespace rhino::document {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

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

// --- [OPERATIONS] ----------------------------------------------------------------------

auto write_facts(const CRhinoFileWriteOptions& options, values::Text_rows& texts) -> std::expected<rhino_document_write, values::Rhino_error> {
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
    return values::present(write_states.encode(options.WriteState()), values::Rhino_error::unsupported).and_then([&](rhino_write_state state) {
        return values::build_from(
            [&](rhino_text target, rhino_text reason) {
                return rhino_document_write{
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
            texts.try_view(values::borrowed(located ? &path : nullptr)),
            texts.try_view(values::borrowed(description)));
    });
}

auto set_destination(CRhinoFileWriteOptions& options, const ON_wString& target) -> std::expected<void, values::Rhino_error> {
    return values::require(!target.IsEmpty(), values::Rhino_error::invalid).and_then([&] {
        ON_UUID format = ON_nil_uuid;
        unsigned int index{};
        const bool model = ON_FileSystemPath::FilePathHas3dmExtension(target.Array(), false);
        const bool supported = model || (CRhinoFileWriteOptions::GetFileTypeIdAndIndexFromFileName(target, format, index) && !ON_UuidIsNil(format));
        return values::require(supported, values::Rhino_error::unsupported).and_then([&] {
            return values::require(((model && options.FileTypeIs3dm()) || options.SetFileTypeIdAndIndex(format, index)) && options.SetFileName(target), values::Rhino_error::invalid);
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
        return values::require(enabled == current || std::invoke(write, staged, enabled), values::Rhino_error::invalid);
    };
    return set_destination(staged, target).and_then([&] { return values::each(write_settings, apply); }).and_then([&] {
        const auto previous = properties.IOSettings();
        const bool textures_changed = previous.SaveTextures() != staged.IncludeTextures();
        const bool compression_changed = previous.UseCompression() != staged.UseCompression();
        const auto restore = boost::scope::make_scope_exit(
            [&, serial = found.RuntimeSerialNumber()] noexcept {
                values::contain([&] {
                    auto open = values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(serial)) | std::views::filter([](const CRhinoDoc& doc) static { return !doc.IsClosing(); });
                    std::ranges::for_each(open, [&](CRhinoDoc& doc) {
                        auto current = doc.Properties().IOSettings();
                        const bool restore_textures = textures_changed && current.SaveTextures() != previous.SaveTextures();
                        const bool restore_compression = compression_changed && current.UseCompression() != previous.UseCompression();
                        if (restore_textures || restore_compression) {
                            current.SetSaveTextures(textures_changed ? previous.SaveTextures() : current.SaveTextures());
                            current.SetUseCompression(compression_changed ? previous.UseCompression() : current.UseCompression());
                            doc.Properties().SetIOSettings(current);
                        }
                    });
                });
            },
            [textures_changed, compression_changed] noexcept { return textures_changed || compression_changed; });
        properties.UpdateIOSettingsFromFileWriteOptions(staged);
        CRhinoFileWriteOptions actual;
        const bool accepted = found.WriteFile(std::move(staged), actual);
        return write_facts(actual, texts).transform([accepted](const rhino_document_write& facts) { return rhino_file_write{.facts = facts, .accepted = accepted, .reserved = {}}; });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_document_write_read(uint32_t document, rhino_rows write) noexcept {
    return values::boundary(
        [document](const rhino_rows& receiver) {
            values::Text_rows texts;
            return document_at(document)
                .and_then([](const CRhinoDoc& found) static { return values::present(found.WriteFileInProgress(), values::Rhino_error::missing); })
                .and_then([&texts](const CRhinoFileWriteOptions& options) { return write_facts(options, texts); })
                .transform([&receiver](const rhino_document_write& facts) { values::deliver(receiver, std::views::single(facts)); });
        },
        values::receiver_of(write));
}

extern "C" rhino_status rhino_document_file_write(const rhino_write_request* request, rhino_rows write) noexcept {
    return values::boundary(
        [](const rhino_rows& receiver, const rhino_write_request& asked) static {
            values::Text_rows texts;
            return values::build_from(std::bind_back(write_file, std::ref(texts)),
                values::present(static_cast<const CRhinoFileWriteOptions*>(asked.options), values::Rhino_error::invalid),
                values::terminated_text(asked.target),
                values::flag_set_of(asked.stated),
                values::flag_set_of(asked.values),
                document_at(asked.document))
                .transform([&receiver](const rhino_file_write& written) { values::deliver(receiver, std::views::single(written)); });
        },
        values::receiver_of(write),
        values::borrowed(request));
}

}
