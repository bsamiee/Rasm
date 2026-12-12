#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <bit>
#include <expected>

#include "rhino/core/boundary.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/document/document.h"

namespace rasm::rhino::document {

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_document_write_read(uint32_t document, void* path, void* reason, rasm_rhino_document_write* write) noexcept {
    return boundary(
        borrowed(write),
        [document](ON_wString& destination_file, ON_wString& failure_text) {
            return document_of(document)
                .and_then([](const CRhinoDoc& found) static { return present(found.WriteFileInProgress(), Refusal::missing); })
                .transform([&destination_file, &failure_text](const CRhinoFileWriteOptions& options) {
                    const bool selected = options.SelectedObjectFilter() || options.SelectedSubobjectFilter();
                    const bool autosave = options.IsAutosave();
                    const bool saves_document = !selected && (autosave ? options.FileTypeIs3dm() : options.FileTypeIsComplete3dm() && options.UpdateDocumentPath());
                    const auto destination = options.ClipboardIsDestination()      ? rasm_rhino_write_destination_clipboard
                                             : options.TemplateFileIsDestination() ? rasm_rhino_write_destination_template
                                             : saves_document                      ? rasm_rhino_write_destination_document
                                                                                   : rasm_rhino_write_destination_export;
                    static_cast<void>(options.GetDestinationFileName(destination_file) || options.GetFileName(destination_file));
                    const auto* const description = options.WriteFailedReasonDescription();
                    failure_text = description != nullptr ? description : L"";
                    return rasm_rhino_document_write{
                        .destination = destination,
                        .file_type = std::bit_cast<rasm_rhino_uuid>(options.FileTypeId()),
                        .failure = options.WriteFailedReason(),
                        .autosave = autosave,
                        .selected = selected,
                        .batch = options.UseBatchMode(),
                        .reserved = 0U,
                    };
                });
        },
        borrowed(static_cast<ON_wString*>(path)),
        borrowed(static_cast<ON_wString*>(reason)));
}

extern "C" rasm_rhino_status rasm_rhino_document_undo_cull(uint32_t document, uint32_t minimum, size_t budget, size_t* remaining) noexcept {
    return boundary(borrowed(remaining), [document, minimum, budget] {
        return require(std::in_range<int>(minimum), Refusal::out_of_range).and_then([=] {
            return document_of(document).transform([=](CRhinoDoc& found) {
                found.CullUndoRecords(static_cast<int>(minimum), budget);
                return found.UndoRecordMemorySize();
            });
        });
    });
}

}
