#include "rhino/render/contents/selection.h"

#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <span>

#include "rhino/events/events.h"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/objects.h"
#include "rhino/values/objects.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/rows.h"

namespace rhino::render {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto content_kinds = values::Correspondence{
    values::Row{.encoded = rasm_rhino_content_kind_material, .decoded = CRhRdkContent::Kinds::Material},
    values::Row{.encoded = rasm_rhino_content_kind_environment, .decoded = CRhRdkContent::Kinds::Environment},
    values::Row{.encoded = rasm_rhino_content_kind_texture, .decoded = CRhRdkContent::Kinds::Texture}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto with_selector(std::uint32_t document, rasm_rhino_content_kind kind, auto operate) -> std::expected<void, values::Rhino_error> {
    return values::build_from(
        [&](CRhinoDoc& doc, CRhRdkContent::Kinds selected) -> std::expected<void, values::Rhino_error> {
            const CRhRdkSdkContentSelector selector{doc, selected};
            return std::invoke(operate, selector);
        },
        values::document_of(document),
        content_kinds.decode(kind));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_content_selection_read(uint32_t document, rasm_rhino_content_kind kind, rasm_rhino_rows ids) noexcept {
    return values::boundary([=] {
        return with_selector(document, kind, [&](const CRhRdkSdkContentSelector& selector) {
            CRhRdkInstanceIdArray selected;
            return values::require(selector.GetSelection(selected), values::Rhino_error::declined).transform([&] { values::deliver(ids, std::span{selected.Array(), selected.UnsignedCount()}); });
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_content_selection_set(uint32_t document, rasm_rhino_content_kind kind, const rasm_rhino_uuid* _Nullable ids, size_t count) noexcept {
    return values::boundary([=] {
        return values::elements_of(ids, count).and_then([&](std::span<const rasm_rhino_uuid> chosen) {
            return with_selector(document, kind, [&](const CRhRdkSdkContentSelector& selector) {
                CRhRdkInstanceIdArray selected;
                return values::assign_range(selected, chosen, [](const rasm_rhino_uuid& id) static { return std::bit_cast<ON_UUID>(id); }).and_then([&] {
                    return values::require(chosen.empty() ? selector.UnselectAllContent() : selector.SetSelection(selected), values::Rhino_error::declined);
                });
            });
        });
    });
}

}
