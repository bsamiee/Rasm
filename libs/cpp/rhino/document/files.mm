#include "rhino/document/files.h"

#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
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

constexpr std::array write_setters{
    values::Row{.encoded = rhino_write_flags_textures, .decoded = &CRhinoFileWriteOptions::SetIncludeTextures},
    values::Row{.encoded = rhino_write_flags_temporary_file, .decoded = &CRhinoFileWriteOptions::SetUseTemporaryFileAndRename},
    values::Row{.encoded = rhino_write_flags_autosave, .decoded = &CRhinoFileWriteOptions::SetIsAutosave},
    values::Row{.encoded = rhino_write_flags_compression, .decoded = &CRhinoFileWriteOptions::SetUseCompression},
    values::Row{.encoded = rhino_write_flags_notes, .decoded = &CRhinoFileWriteOptions::SetIncludeNotes},
    values::Row{.encoded = rhino_write_flags_reference_models, .decoded = &CRhinoFileWriteOptions::SetIncludeReferenceModelInformation},
    values::Row{.encoded = rhino_write_flags_selected_subobjects, .decoded = &CRhinoFileWriteOptions::SetSelectedSubobjectFilter},
    values::Row{.encoded = rhino_write_flags_batch_mode, .decoded = &CRhinoFileWriteOptions::SetUseBatchMode},
    values::Row{.encoded = rhino_write_flags_allow_headless_ui, .decoded = &CRhinoFileWriteOptions::SetAllowUserInterfaceWithHeadlessDocument}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WRITES]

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
    return values::present(write_states.encode(options.WriteState()), values::Rhino_error::unsupported).transform([&](rhino_write_state state) {
        return rhino_document_write{
            .file_type = std::bit_cast<rhino_uuid>(options.FileTypeId()),
            .path = located ? texts.view(path) : rhino_text{},
            .reason = description == nullptr ? rhino_text{} : texts.view(std::wstring_view{description}),
            .destination = destination,
            .state = state,
            .file_type_index = options.FileTypeIndex(),
            .failure = options.WriteFailedReason(),
            .autosave = autosave,
            .selected = selected,
            .batch = options.UseBatchMode(),
            .reserved = {}
        };
    });
}

auto restore_io_settings(CRhinoDocProperties& properties, const ON_3dmIOSettings& prior) noexcept -> void {
    values::contain([&properties, prior] {
        const ON_3dmIOSettings current = properties.IOSettings();
        const bool changed = current.SaveTextures() != prior.SaveTextures() || current.UseCompression() != prior.UseCompression() || current.m_idef_link_update != prior.m_idef_link_update;
        std::ranges::for_each(changed ? std::optional<ON_3dmIOSettings>{prior} : std::nullopt, [&properties](const ON_3dmIOSettings& saved) { properties.SetIOSettings(saved); });
    });
}

auto write_file(const CRhinoFileWriteOptions& options, const ON_wString& target, rhino_write_flags stated, rhino_write_flags chosen, CRhinoDoc& found, values::Text_rows& texts)
    -> std::expected<rhino_file_write, values::Rhino_error> {
    CRhinoDocProperties& properties = found.Properties();
    const ON_3dmIOSettings prior_io = properties.IOSettings();
    const bool want_compression = options.UseCompression();
    const bool want_notes = options.IncludeNotes();
    const bool want_reference_models = options.IncludeReferenceModelInformation();
    const bool want_batch_mode = options.UseBatchMode();
    const bool want_headless_ui = options.AllowUserInterfaceWithHeadlessDocument();
    CRhinoFileWriteOptions staged{options};
    properties.UpdateFileWriteOptionsFromIOSettings(staged);
    return values::require(staged.SetUseCompression(want_compression) && staged.SetIncludeNotes(want_notes) && staged.SetIncludeReferenceModelInformation(want_reference_models)
                               && staged.SetUseBatchMode(want_batch_mode) && staged.SetAllowUserInterfaceWithHeadlessDocument(want_headless_ui),
        values::Rhino_error::invalid)
        .and_then([&] {
            return values::each(write_setters | std::views::filter([stated](const auto& setter) { return magic_enum::enum_flags_test(stated, setter.encoded); }),
                [&](const auto& setter) { return values::require(std::invoke(setter.decoded, staged, magic_enum::enum_flags_test(chosen, setter.encoded)), values::Rhino_error::invalid); });
        })
        .and_then([&] {
            ON_UUID format = ON_nil_uuid;
            unsigned int index = 0U;
            const bool has_exporter = CRhinoFileWriteOptions::GetFileTypeIdAndIndexFromFileName(target, format, index) && !ON_UuidIsNil(format);
            const bool is_3dm = ON_FileSystemPath::FileNameExtensionFromPath(static_cast<const wchar_t*>(target)).EqualOrdinal(L".3dm", true);
            return values::require(!values::view_of(target).empty(), values::Rhino_error::invalid)
                .and_then([is_3dm, has_exporter] { return values::require(is_3dm || has_exporter, values::Rhino_error::unsupported); })
                .and_then([&] { return values::require((!has_exporter || staged.SetFileTypeIdAndIndex(format, index)) && staged.SetFileName(target), values::Rhino_error::invalid); });
        })
        .and_then([&] {
            const auto restore = boost::scope::make_scope_exit([&properties, prior_io] noexcept { restore_io_settings(properties, prior_io); });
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
