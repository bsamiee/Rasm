#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <bit>
#include <expected>
#include <utility>

#include "rhino/core/boundary.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/document/document.h"

namespace rasm::rhino::document {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

static_assert(std::to_underlying(CRhinoFileWriteOptions::kNotWriting) == rasm_rhino_write_state_idle && std::to_underlying(CRhinoFileWriteOptions::kWriteInProgress) == rasm_rhino_write_state_writing
              && std::to_underlying(CRhinoFileWriteOptions::kWriteSucceeded) == rasm_rhino_write_state_succeeded
              && std::to_underlying(CRhinoFileWriteOptions::kWriteFailed) == rasm_rhino_write_state_failed);

auto write_facts(const CRhinoFileWriteOptions& options, ON_wString& path, ON_wString& reason) -> rasm_rhino_document_write {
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
    return {
        .destination = destination,
        .state = static_cast<rasm_rhino_write_state>(options.WriteState()),
        .file_type = std::bit_cast<rasm_rhino_uuid>(options.FileTypeId()),
        .file_type_index = options.FileTypeIndex(),
        .failure = options.WriteFailedReason(),
        .autosave = autosave,
        .selected = selected,
        .batch = options.UseBatchMode(),
        .reserved = 0U,
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_document_write_read(uint32_t document, void* path, void* reason, rasm_rhino_document_write* write) noexcept {
    return boundary(
        borrowed(write),
        [document](ON_wString& destination_file, ON_wString& failure_text) {
            return document_of(document)
                .and_then([](const CRhinoDoc& found) static { return present(found.WriteFileInProgress(), Refusal::missing); })
                .transform([&](const CRhinoFileWriteOptions& options) { return write_facts(options, destination_file, failure_text); });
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
                return require(request.SetFileName(target_path), Refusal::invalid).transform([&] {
                    CRhinoFileWriteOptions actual;
                    const bool accepted = found.WriteFile(std::move(request), actual);
                    return rasm_rhino_document_written{.facts = write_facts(actual, actual_path, actual_reason), .accepted = static_cast<std::uint8_t>(accepted), .reserved = {}};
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
