#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <rhinoSdkPlugInDeclare.h>

#include <atomic>
#include <bit>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <utility>

#include "rhino/display/state.hpp"
#include "rhino/events/state.hpp"
#include "rhino/grips/state.hpp"
#include "rhino/input/state.hpp"
#include "rhino/runtime/boundary.hpp"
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

enum class Pool_serial : std::uint8_t {
    pick_filters = 1U,
    watchers = 2U,
    images = 3U,
    lists = 4U,
    hosts = 5U,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto session_of(const ON_UUID& product) -> std::reference_wrapper<rasm_rhino_session> {
    const auto shared = std::make_shared<rasm_rhino_session>();
    shared->widgets = std::make_shared<widgets::State>(product);
    shared->grips = std::make_shared<grips::State>(product);
    shared->input = std::make_unique<input::State>(input::State{.pick_filters{std::to_underlying(Pool_serial::pick_filters)}});
    shared->ui = std::make_shared<ui::State>();
    shared->events = std::make_unique<events::State>(product, std::to_underlying(Pool_serial::watchers));
    shared->display = std::make_shared<display::State>(display::State{
        .images{std::to_underlying(Pool_serial::images)},
        .lists{std::to_underlying(Pool_serial::lists)},
        .hosts{std::to_underlying(Pool_serial::hosts)},
    });
    shared->self = shared;
    return std::ref(*shared);
}

auto open_session(std::uint64_t interface_digest, const ON_UUID& product) -> std::expected<std::reference_wrapper<rasm_rhino_session>, Refusal> {
    return all(require(::RhinoIsMainThread(), Refusal::declined),
               require(interface_digest == RASM_RHINO_INTERFACE_DIGEST && RhinoSdkVersion() == RHINO_SDK_VERSION && RhinoSdkServiceRelease() >= RHINO_SDK_SERVICE_RELEASE, Refusal::unsupported),
               require(!ON_UuidIsNil(product), Refusal::invalid))
        .and_then([] { return Protected_region::prepare(); })
        .transform([&product] { return session_of(product); });
}

auto release_handle(rasm_rhino_session& session, rasm_rhino_handle handle) -> std::expected<void, Refusal> {
    switch (handle.pool) {
    case std::to_underlying(Pool_serial::pick_filters):
        return session.input->release(handle);
    case std::to_underlying(Pool_serial::watchers):
        return session.events->release(handle);
    case std::to_underlying(Pool_serial::images):
    case std::to_underlying(Pool_serial::lists):
    case std::to_underlying(Pool_serial::hosts):
        return display::release(*session.display, handle);
    default:
        return std::unexpected{Refusal::mismatched};
    }
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_open(uint64_t interface_digest, rasm_rhino_uuid product, rasm_rhino_session* _Nullable* _Nonnull session) noexcept {
    return boundary(borrowed(session), [interface_digest, product] { return open_session(interface_digest, std::bit_cast<ON_UUID>(product)); });
}

extern "C" void rasm_rhino_close(rasm_rhino_session* session) noexcept {
    void_boundary([session] {
        if (session != nullptr && !session->closing.exchange(true, std::memory_order_acq_rel)) {
            std::shared_ptr<rasm_rhino_session> owned = std::exchange(session->self, nullptr);
            Protected_region::end(std::move(owned));
        }
    });
}

extern "C" rasm_rhino_status rasm_rhino_release(rasm_rhino_session* session, rasm_rhino_handle handle) noexcept {
    return boundary([session, handle] { return present(session, Refusal::invalid).and_then([handle](rasm_rhino_session& held) { return release_handle(held, handle); }); });
}

}
