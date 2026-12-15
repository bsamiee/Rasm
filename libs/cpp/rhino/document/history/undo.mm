#include "rhino/document/history/undo.h"

#include <cstddef>
#include <cstdint>
#include <utility>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"

namespace rhino::document {

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_undo_cull(uint32_t document, uint32_t minimum, size_t budget, rasm_rhino_undo_result* result) noexcept {
    return values::boundary(values::borrowed(result), [document, minimum, budget] {
        return values::require(std::in_range<int>(minimum), values::Rhino_error::out_of_range).and_then([=] {
            return values::document_of(document).transform([=](CRhinoDoc& found) {
                const auto removed = found.CullUndoRecords(static_cast<int>(minimum), budget);
                return rasm_rhino_undo_result{.remaining_bytes = found.UndoRecordMemorySize(), .records_removed = removed, .reserved = 0U};
            });
        });
    });
}

}
