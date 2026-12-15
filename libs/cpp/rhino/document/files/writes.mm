#include "rhino/document/files/writes.h"

#include <magic_enum/magic_enum_flags.hpp>

#include <array>
#include <bit>
#include <cstdint>
#include <expected>
#include <functional>
#include <ranges>
#include <string_view>
#include <utility>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/objects.h"
#include "rhino/values/objects.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/rows.h"
#include "rhino/values/text.h"
#include "rhino/values/text.hpp"

namespace rhino::document {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto write_states = values::Correspondence{
    values::Row{.encoded = rasm_rhino_write_state_idle, .decoded = CRhinoFileWriteOptions::kNotWriting},
    values::Row{.encoded = rasm_rhino_write_state_writing, .decoded = CRhinoFileWriteOptions::kWriteInProgress},
    values::Row{.encoded = rasm_rhino_write_state_succeeded, .decoded = CRhinoFileWriteOptions::kWriteSucceeded},
    values::Row{.encoded = rasm_rhino_write_state_failed, .decoded = CRhinoFileWriteOptions::kWriteFailed}
};

constexpr std::array write_setters{
    values::Row{.encoded = rasm_rhino_write_flags_textures, .decoded = &CRhinoFileWriteOptions::SetIncludeTextures},
    values::Row{.encoded = rasm_rhino_write_flags_temporary_file, .decoded = &CRhinoFileWriteOptions::SetUseTemporaryFileAndRename},
    values::Row{.encoded = rasm_rhino_write_flags_autosave, .decoded = &CRhinoFileWriteOptions::SetIsAutosave}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto write_facts(const CRhinoFileWriteOptions& options, bool accepted, values::Text_rows& texts) -> std::expected<rasm_rhino_document_write, values::Rhino_error> {
    const auto state = write_states.encode(options.WriteState());
    const bool selected = options.SelectedObjectFilter() || options.SelectedSubobjectFilter();
    const bool autosave = options.IsAutosave();
    const bool saves_document = !selected && (autosave ? options.FileTypeIs3dm() : options.FileTypeIsComplete3dm() && options.UpdateDocumentPath());
    const auto destination = options.ClipboardIsDestination()      ? rasm_rhino_write_destination_clipboard
                             : options.TemplateFileIsDestination() ? rasm_rhino_write_destination_template
                             : saves_document                      ? rasm_rhino_write_destination_document
                                                                   : rasm_rhino_write_destination_export;
    ON_wString path;
    const bool located = options.GetDestinationFileName(path) || options.GetFileName(path);
    const auto* const description = options.WriteFailedReasonDescription();
    return values::require(state.has_value(), values::Rhino_error::unsupported).transform([&] {
        return rasm_rhino_document_write{
            .file_type = std::bit_cast<rasm_rhino_uuid>(options.FileTypeId()),
            .path = located ? texts.view(std::wstring_view{path.Array(), path.UnsignedLength()}) : rasm_rhino_text{},
            .reason = description == nullptr ? rasm_rhino_text{} : texts.view(description),
            .destination = destination,
            .state = *state,
            .file_type_index = options.FileTypeIndex(),
            .failure = options.WriteFailedReason(),
            .autosave = autosave,
            .selected = selected,
            .batch = options.UseBatchMode(),
            .accepted = accepted,
            .reserved = {}
        };
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_document_write_read(uint32_t document, rasm_rhino_rows write) noexcept {
    return values::boundary([document, write] {
        values::Text_rows texts;
        return values::document_of(document)
            .and_then([](const CRhinoDoc& found) static { return values::present(found.WriteFileInProgress(), values::Rhino_error::missing); })
            .and_then([&texts](const CRhinoFileWriteOptions& options) { return write_facts(options, false, texts); })
            .transform([&write](const rasm_rhino_document_write& facts) { values::deliver(write, std::views::single(facts)); });
    });
}

extern "C" rasm_rhino_status rasm_rhino_document_file_write(const rasm_rhino_write_request* request, rasm_rhino_rows write) noexcept {
    return values::boundary(
        [write](const rasm_rhino_write_request& asked) {
            return values::build_from(
                [&write](const CRhinoFileWriteOptions& options, const ON_wString& target, rasm_rhino_write_flags stated, rasm_rhino_write_flags chosen, CRhinoDoc& found) {
                    CRhinoFileWriteOptions staged{options};
                    ON_UUID format = ON_nil_uuid;
                    unsigned int index = 0U;
                    const bool has_exporter = CRhinoFileWriteOptions::GetFileTypeIdAndIndexFromFileName(target, format, index) && !ON_UuidIsNil(format);
                    return values::each(write_setters, [&](const auto& setter) {
                        return values::require(!magic_enum::enum_flags_test(stated, setter.encoded) || std::invoke(setter.decoded, staged, magic_enum::enum_flags_test(chosen, setter.encoded)),
                            values::Rhino_error::invalid);
                    }).and_then([&] {
                          return values::require((!has_exporter || staged.SetFileTypeIdAndIndex(format, index)) && staged.SetFileName(target), values::Rhino_error::invalid);
                      }).and_then([&] {
                        CRhinoFileWriteOptions actual;
                        const bool accepted = found.WriteFile(std::move(staged), actual);
                        values::Text_rows texts;
                        return write_facts(actual, accepted, texts).transform([&write](const rasm_rhino_document_write& facts) { values::deliver(write, std::views::single(facts)); });
                    });
                },
                values::present(static_cast<const CRhinoFileWriteOptions*>(asked.options), values::Rhino_error::invalid),
                values::wide_text(asked.target),
                values::flag_set_of(asked.stated),
                values::flag_set_of(asked.values),
                values::document_of(asked.document));
        },
        values::borrowed(request));
}

}
