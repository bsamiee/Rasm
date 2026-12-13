#include <bit>
#include <cstdint>
#include <expected>
#include <utility>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/document/document.h"

namespace rasm::rhino::document {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto write_states = Correspondence{
    Row{.encoded = rasm_rhino_write_state_idle, .decoded = CRhinoFileWriteOptions::kNotWriting},
    Row{.encoded = rasm_rhino_write_state_writing, .decoded = CRhinoFileWriteOptions::kWriteInProgress},
    Row{.encoded = rasm_rhino_write_state_succeeded, .decoded = CRhinoFileWriteOptions::kWriteSucceeded},
    Row{.encoded = rasm_rhino_write_state_failed, .decoded = CRhinoFileWriteOptions::kWriteFailed},
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto write_facts(const CRhinoFileWriteOptions& options, ON_wString& path, ON_wString& reason) -> std::expected<rasm_rhino_document_write, Refusal> {
    const auto state = write_states.encode(options.WriteState());
    const bool selected = options.SelectedObjectFilter() || options.SelectedSubobjectFilter();
    const bool autosave = options.IsAutosave();
    const bool saves_document = !selected && (autosave ? options.FileTypeIs3dm() : options.FileTypeIsComplete3dm() && options.UpdateDocumentPath());
    const auto destination = options.ClipboardIsDestination()      ? rasm_rhino_write_destination_clipboard
                             : options.TemplateFileIsDestination() ? rasm_rhino_write_destination_template
                             : saves_document                      ? rasm_rhino_write_destination_document
                                                                   : rasm_rhino_write_destination_export;
    static_cast<void>(options.GetDestinationFileName(path) || options.GetFileName(path));
    const auto* const description = options.WriteFailedReasonDescription();
    reason = description != nullptr ? description : L"";
    return require(state.has_value(), Refusal::unsupported).transform([&] {
        return rasm_rhino_document_write{
            .destination = destination,
            .state = *state,
            .file_type = std::bit_cast<rasm_rhino_uuid>(options.FileTypeId()),
            .file_type_index = options.FileTypeIndex(),
            .failure = options.WriteFailedReason(),
            .autosave = static_cast<std::uint8_t>(autosave),
            .selected = static_cast<std::uint8_t>(selected),
            .batch = static_cast<std::uint8_t>(options.UseBatchMode()),
            .reserved = 0U,
        };
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_document_write_read(uint32_t document, void* path, void* reason, rasm_rhino_document_write* write) noexcept {
    return boundary(
        borrowed(write),
        [document](ON_wString& destination_file, ON_wString& failure_text) {
            return document_of(document)
                .and_then([](const CRhinoDoc& found) static { return present(found.WriteFileInProgress(), Refusal::missing); })
                .and_then([&](const CRhinoFileWriteOptions& options) { return write_facts(options, destination_file, failure_text); });
        },
        borrowed(static_cast<ON_wString*>(path)),
        borrowed(static_cast<ON_wString*>(reason)));
}

extern "C" rasm_rhino_status rasm_rhino_document_file_write(uint32_t document, const void* target, const void* options, void* path, void* reason, rasm_rhino_document_written* result) noexcept {
    return boundary(
        borrowed(result),
        [document](const ON_wString& target_path, const CRhinoFileWriteOptions& requested_options, ON_wString& actual_path, ON_wString& actual_reason) {
            return document_of(document).and_then([&](CRhinoDoc& found) {
                CRhinoFileWriteOptions request{requested_options};
                ON_UUID format = ON_nil_uuid;
                unsigned int index = 0;
                const bool has_exporter = CRhinoFileWriteOptions::GetFileTypeIdAndIndexFromFileName(target_path, format, index) && !ON_UuidIsNil(format);
                static_cast<void>(!has_exporter || request.SetFileTypeIdAndIndex(format, index));
                return require(request.SetFileName(target_path), Refusal::invalid).and_then([&] {
                    CRhinoFileWriteOptions actual;
                    const bool accepted = found.WriteFile(std::move(request), actual);
                    return write_facts(actual, actual_path, actual_reason).transform([accepted](rasm_rhino_document_write facts) {
                        return rasm_rhino_document_written{.facts = facts, .accepted = static_cast<std::uint8_t>(accepted), .reserved = {}};
                    });
                });
            });
        },
        borrowed(static_cast<const ON_wString*>(target)),
        borrowed(static_cast<const CRhinoFileWriteOptions*>(options)),
        borrowed(static_cast<ON_wString*>(path)),
        borrowed(static_cast<ON_wString*>(reason)));
}

extern "C" rasm_rhino_status rasm_rhino_document_undo_cull(uint32_t document, uint32_t minimum, size_t budget, rasm_rhino_undo_cull* result) noexcept {
    return boundary(borrowed(result), [document, minimum, budget] {
        return require(std::in_range<int>(minimum), Refusal::out_of_range).and_then([=] {
            return document_of(document).transform([=](CRhinoDoc& found) {
                const auto removed = found.CullUndoRecords(static_cast<int>(minimum), budget);
                return rasm_rhino_undo_cull{.remaining_bytes = found.UndoRecordMemorySize(), .records_removed = removed, .reserved = 0U};
            });
        });
    });
}

}
