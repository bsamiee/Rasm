#include "rhino/document/files/writes.h"

#include <magic_enum/magic_enum_flags.hpp>

#include <array>
#include <bit>
#include <expected>
#include <functional>
#include <ranges>
#include <string_view>
#include <utility>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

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

auto write_facts(const CRhinoFileWriteOptions& options, values::Text_rows& texts) -> std::expected<rasm_rhino_document_write, values::Rhino_error> {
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
            .path = located ? texts.view(path) : rasm_rhino_text{},
            .reason = description == nullptr ? rasm_rhino_text{} : texts.view(std::wstring_view{description}),
            .destination = destination,
            .state = *state,
            .file_type_index = options.FileTypeIndex(),
            .failure = options.WriteFailedReason(),
            .autosave = autosave,
            .selected = selected,
            .batch = options.UseBatchMode(),
            .accepted = {},
            .reserved = {}
        };
    });
}

auto write_file(const CRhinoFileWriteOptions& options, const ON_wString& target, rasm_rhino_write_flags stated, rasm_rhino_write_flags chosen, CRhinoDoc& found, values::Text_rows& texts)
    -> std::expected<rasm_rhino_document_write, values::Rhino_error> {
    CRhinoFileWriteOptions staged{options};
    CRhinoFileWriteOptions actual;
    ON_UUID format = ON_nil_uuid;
    unsigned int index = 0U;
    const bool has_exporter = CRhinoFileWriteOptions::GetFileTypeIdAndIndexFromFileName(target, format, index) && !ON_UuidIsNil(format);
    return values::each(write_setters, [&](const auto& setter) {
        return values::require(
            !magic_enum::enum_flags_test(stated, setter.encoded) || std::invoke(setter.decoded, staged, magic_enum::enum_flags_test(chosen, setter.encoded)), values::Rhino_error::invalid);
    }).and_then([&] {
          return values::require((!has_exporter || staged.SetFileTypeIdAndIndex(format, index)) && staged.SetFileName(target), values::Rhino_error::invalid);
      }).and_then([&] {
        const bool accepted = found.WriteFile(std::move(staged), actual);
        return write_facts(actual, texts).transform([accepted](rasm_rhino_document_write facts) {
            facts.accepted = accepted;
            return facts;
        });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_document_write_read(uint32_t document, rasm_rhino_rows write) noexcept {
    return values::boundary(
        [document, write](const auto&) {
            values::Text_rows texts;
            return values::document_of(document)
                .and_then([](const CRhinoDoc& found) static { return values::present(found.WriteFileInProgress(), values::Rhino_error::missing); })
                .and_then([&texts](const CRhinoFileWriteOptions& options) { return write_facts(options, texts); })
                .transform([&write](const rasm_rhino_document_write& facts) { values::deliver(write, std::views::single(facts)); });
        },
        values::borrowed(write.receive));
}

extern "C" rasm_rhino_status rasm_rhino_document_file_write(const rasm_rhino_write_request* request, rasm_rhino_rows write) noexcept {
    return values::boundary(
        [write](const auto&, const rasm_rhino_write_request& asked) {
            values::Text_rows texts;
            return values::build_from(std::bind_back(write_file, std::ref(texts)),
                values::present(static_cast<const CRhinoFileWriteOptions*>(asked.options), values::Rhino_error::invalid),
                values::wide_text(asked.target),
                values::flag_set_of(asked.stated),
                values::flag_set_of(asked.values),
                values::document_of(asked.document))
                .transform([&write](const rasm_rhino_document_write& facts) { values::deliver(write, std::views::single(facts)); });
        },
        values::borrowed(write.receive),
        values::borrowed(request));
}

}
