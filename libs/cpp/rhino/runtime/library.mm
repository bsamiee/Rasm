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
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/main_thread.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"
#include "rhino/ui/state.hpp"
#include "rhino/widgets/state.hpp"

namespace rasm::rhino {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

using Release = auto (*)(rasm_rhino_session& session, rasm_rhino_handle handle) -> rasm_rhino_status;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto session_of(const ON_UUID& product) -> std::unique_ptr<rasm_rhino_session> {
    std::uint32_t serial = 0U;
    const auto next = [&serial] noexcept { return serial += 1U; };
    return std::make_unique<rasm_rhino_session>(rasm_rhino_session{
        .widgets = std::make_shared<widgets::State>(product),
        .grips = std::make_shared<grips::State>(product),
        .input = std::make_unique<input::State>(input::State{.pick_filters{next()}}),
        .ui = std::make_shared<ui::State>(),
        .events = std::make_unique<events::State>(product, next()),
        .display = std::make_shared<display::State>(display::State{.images{next()}, .lists{next()}, .hosts{next()}}),
    });
}

auto open_session(std::uint64_t interface_digest, const ON_UUID& product) -> std::expected<std::unique_ptr<rasm_rhino_session>, Refusal> {
    return all(require(::RhinoIsMainThread(), Refusal::declined),
               require(interface_digest == RASM_RHINO_INTERFACE_DIGEST && RhinoSdkVersion() == RHINO_SDK_VERSION && RhinoSdkServiceRelease() >= RHINO_SDK_SERVICE_RELEASE, Refusal::unsupported),
               require(!ON_UuidIsNil(product), Refusal::invalid))
        .transform([&product] { return session_of(product); });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

constexpr auto releases = std::to_array<Release>({
    [](rasm_rhino_session& session, rasm_rhino_handle handle) { return status_of(display::release(*session.display, handle)); },
    [](rasm_rhino_session& session, rasm_rhino_handle handle) { return status_of(session.input->release(handle)); },
    [](rasm_rhino_session& session, rasm_rhino_handle handle) { return status_of(session.events->release(handle)); },
});

}

extern "C" rasm_rhino_status rasm_rhino_open(uint64_t interface_digest, rasm_rhino_uuid product, rasm_rhino_session* _Nullable* _Nonnull session) noexcept {
    return status_of(open_session(interface_digest, std::bit_cast<ON_UUID>(product)), *session);
}

extern "C" void rasm_rhino_close(rasm_rhino_session* session) noexcept { Protected_region::end(std::unique_ptr<rasm_rhino_session>{session}); }

extern "C" rasm_rhino_status rasm_rhino_release(rasm_rhino_session* session, rasm_rhino_handle handle) noexcept {
    return std::ranges::fold_left(
        releases, rasm_rhino_status_mismatched, [session, handle](rasm_rhino_status answer, Release release) { return answer == rasm_rhino_status_mismatched ? release(*session, handle) : answer; });
}

}
