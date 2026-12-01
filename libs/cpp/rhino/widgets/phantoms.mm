#include <expected>
#include <memory>

#include "rhino/display/drawing.h"
#include "rhino/display/drawing.hpp"
#include "rhino/runtime/main_thread.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"
#include "rhino/widgets/state.hpp"
#include "rhino/widgets/widgets.h"

namespace rasm::rhino::widgets {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto insert_phantom(CRhinoDoc& document, const std::shared_ptr<ObjectBinding>& binding, const State& widgets) -> std::expected<ON_UUID, Refusal> {
    auto made = std::make_unique<DefinedPhantomObject>(binding, widgets.phantom(), document.DefaultObjectAttributes());
    if (!document.AddObject(made.get())) {
        return std::unexpected{Refusal::Declined};
    }
    return made.release()->ModelObjectId();
}

}

// --- [SERVICES] ------------------------------------------------------------------------

auto DefinedPhantomObject::AddToDocNotification() -> void {
    CRhinoPhantomObject::AddToDocNotification();
    complete_drop(display::Clock::now());
}

auto DefinedPhantomObject::DeleteFromDocNotification() -> void {
    CRhinoPhantomObject::DeleteFromDocNotification();
    post([binding = binding()] { notify_end(binding, RasmRhinoDisplayEventKindRemoved); });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_widgets_phantom_object_add(RasmRhinoSession* session, RasmRhinoHandle list, const RasmRhinoObjectHost* object_host, RasmRhinoHandle* host) noexcept {
    return status_of(attach(*session, list, *object_host, insert_phantom), *host);
}

}
