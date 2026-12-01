#include <rhinoSdkPlugInDeclare.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <expected>
#include <memory>

#include "rhino/display/display.h"
#include "rhino/display/state.hpp"
#include "rhino/events/events.h"
#include "rhino/events/state.hpp"
#include "rhino/input/input.h"
#include "rhino/input/state.hpp"
#include "rhino/runtime/retirement.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"
#include "rhino/ui/state.hpp"
#include "rhino/ui/ui.h"
#include "rhino/widgets/state.hpp"
#include "rhino/widgets/widgets.h"

namespace rasm::rhino {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

using Ending = auto (*)(RasmRhinoSession& session, RasmRhinoHandle handle) -> RasmRhinoStatus;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto open_session(std::uint64_t face_digest, const ON_UUID& product) -> std::expected<std::unique_ptr<RasmRhinoSession>, Refusal> {
    return !::RhinoIsMainThread()                                                                                                                    ? std::unexpected{Refusal::Declined}
           : face_digest != RASM_RHINO_FACE_DIGEST || RhinoSdkVersion() != RHINO_SDK_VERSION || RhinoSdkServiceRelease() < RHINO_SDK_SERVICE_RELEASE ? std::unexpected{Refusal::Unsupported}
           : ON_UuidIsNil(product) ? std::unexpected{Refusal::Invalid}
                                   : std::expected<std::unique_ptr<RasmRhinoSession>, Refusal>{std::make_unique<RasmRhinoSession>(RasmRhinoSession{
                                         .widgets = std::make_shared<widgets::State>(product),
                                         .input = std::make_unique<input::State>(),
                                         .ui = std::make_shared<ui::State>(),
                                         .events = std::make_unique<events::State>(product),
                                         .display = std::make_unique<display::State>(),
                                     })};
}

// --- [COMPOSITION] ---------------------------------------------------------------------

constexpr auto endings = std::to_array<Ending>({
    [](RasmRhinoSession& session, RasmRhinoHandle handle) { return rasm_rhino_display_cache_handle_remove(&session, {.handle = handle}); },
    [](RasmRhinoSession& session, RasmRhinoHandle handle) { return rasm_rhino_input_pick_filter_remove(&session, {.handle = handle}); },
    [](RasmRhinoSession& session, RasmRhinoHandle handle) { return rasm_rhino_events_watcher_unregister(&session, {.handle = handle}); },
    [](RasmRhinoSession& session, RasmRhinoHandle handle) { return rasm_rhino_ui_object_remove(&session, {.handle = handle}); },
    [](RasmRhinoSession& session, RasmRhinoHandle handle) { return rasm_rhino_widgets_delete(&session, {.handle = handle}); },
    [](RasmRhinoSession& session, RasmRhinoHandle handle) { return rasm_rhino_widgets_phantom_object_delete(&session, {.handle = handle}); },
});

}

extern "C" RasmRhinoStatus rasm_rhino_open(uint64_t face_digest, RasmRhinoUuid product, RasmRhinoSession* _Nullable* _Nonnull session) noexcept {
    return status_of(open_session(face_digest, std::bit_cast<ON_UUID>(product)), *session);
}

extern "C" void rasm_rhino_close(RasmRhinoSession* _Nonnull session) noexcept { ProtectedRegion::end(std::unique_ptr<RasmRhinoSession>{session}); }

extern "C" RasmRhinoStatus rasm_rhino_release(RasmRhinoSession* _Nonnull session, RasmRhinoHandle handle) noexcept {
    return std::ranges::fold_left(
        endings, RasmRhinoStatusMismatched, [session, handle](RasmRhinoStatus answer, Ending ending) { return answer == RasmRhinoStatusMismatched ? ending(*session, handle) : answer; });
}

}
