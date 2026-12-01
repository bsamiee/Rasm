#include <rhinoSdkPlugInDeclare.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <expected>
#include <memory>

#include "rhino/display/state.hpp"
#include "rhino/events/state.hpp"
#include "rhino/grips/state.hpp"
#include "rhino/input/state.hpp"
#include "rhino/runtime/retirement.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"
#include "rhino/ui/state.hpp"
#include "rhino/widgets/state.hpp"

namespace rasm::rhino {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

using Ending = auto (*)(RasmRhinoSession& session, RasmRhinoHandle handle) -> RasmRhinoStatus;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto session_of(const ON_UUID& product) -> std::unique_ptr<RasmRhinoSession> {
    std::uint32_t serial = 0U;
    const auto next = [&serial] noexcept { return serial += 1U; };
    return std::make_unique<RasmRhinoSession>(RasmRhinoSession{
        .widgets = std::make_shared<widgets::State>(product),
        .grips = std::make_shared<grips::State>(product),
        .input = std::make_unique<input::State>(input::State{.pick_filters{next()}}),
        .ui = std::make_shared<ui::State>(),
        .events = std::make_unique<events::State>(product, next()),
        .display = std::make_shared<display::State>(display::State{.images{next()}, .lists{next()}, .hosts{next()}, .extents = nullptr}),
    });
}

auto open_session(std::uint64_t interface_digest, const ON_UUID& product) -> std::expected<std::unique_ptr<RasmRhinoSession>, Refusal> {
    return !::RhinoIsMainThread()                                                                                                                              ? std::unexpected{Refusal::Declined}
           : interface_digest != RASM_RHINO_INTERFACE_DIGEST || RhinoSdkVersion() != RHINO_SDK_VERSION || RhinoSdkServiceRelease() < RHINO_SDK_SERVICE_RELEASE ? std::unexpected{Refusal::Unsupported}
           : ON_UuidIsNil(product) ? std::unexpected{Refusal::Invalid}
                                   : std::expected<std::unique_ptr<RasmRhinoSession>, Refusal>{session_of(product)};
}

// --- [COMPOSITION] ---------------------------------------------------------------------

constexpr auto endings = std::to_array<Ending>({
    [](RasmRhinoSession& session, RasmRhinoHandle handle) { return status_of(display::release(*session.display, handle)); },
    [](RasmRhinoSession& session, RasmRhinoHandle handle) { return status_of(session.input->release(handle)); },
    [](RasmRhinoSession& session, RasmRhinoHandle handle) { return status_of(session.events->release(handle)); },
});

}

extern "C" RasmRhinoStatus rasm_rhino_open(uint64_t interface_digest, RasmRhinoUuid product, RasmRhinoSession* _Nullable* _Nonnull session) noexcept {
    return status_of(open_session(interface_digest, std::bit_cast<ON_UUID>(product)), *session);
}

extern "C" void rasm_rhino_close(RasmRhinoSession* _Nonnull session) noexcept { ProtectedRegion::end(std::unique_ptr<RasmRhinoSession>{session}); }

extern "C" RasmRhinoStatus rasm_rhino_release(RasmRhinoSession* _Nonnull session, RasmRhinoHandle handle) noexcept {
    return std::ranges::fold_left(
        endings, RasmRhinoStatusMismatched, [session, handle](RasmRhinoStatus answer, Ending ending) { return answer == RasmRhinoStatusMismatched ? ending(*session, handle) : answer; });
}

}
