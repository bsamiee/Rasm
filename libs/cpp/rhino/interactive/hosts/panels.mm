#include "rhino/interactive/hosts/panels.h"

#include <RhinoSdkUiDockbarTab.h>

#include <bit>
#include <cstdint>

#include "rhino/document/documents.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/identities.h"

namespace rhino::interactive::hosts {

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" rhino_status rhino_panel_visible(uint32_t document, rhino_uuid panel, bool selected, bool* visible) noexcept {
    return values::boundary(
        values::borrowed(visible), [=] { return document::document_at(document).transform([=](const CRhinoDoc& doc) { return RhinoUiIsTabVisible(doc, std::bit_cast<ON_UUID>(panel), selected); }); });
}

extern "C" rhino_status rhino_panel_open(uint32_t document, rhino_uuid panel, bool selected) noexcept {
    return values::boundary([=] { return document::document_at(document).transform([=](const CRhinoDoc& doc) { RhinoUiShowDockbarTab(doc, std::bit_cast<ON_UUID>(panel), true, selected); }); });
}

}
