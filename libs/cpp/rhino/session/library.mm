#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <pthread.h>
#include <rhinoSdkPlugInDeclare.h>

#include <array>
#include <atomic>
#include <bit>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <utility>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/main_thread.hpp"
#include "rhino/core/runtime.h"
#include "rhino/core/status.hpp"
#include "rhino/document/state.hpp"
#include "rhino/events/state.hpp"
#include "rhino/interactive/hosts/grips/state.hpp"
#include "rhino/interactive/hosts/overlay/overlay.hpp"
#include "rhino/interactive/hosts/widget/state.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/session/session.hpp"
#include "rhino/viewport/state.hpp"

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

using Releaser = auto (*)(rasm_rhino_session&, rasm_rhino_handle) -> std::expected<void, Refusal>;

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(std::to_underlying(Pool_serial::pick_filters) == 1U && std::to_underlying(Pool_serial::watchers) == 2U && std::to_underlying(Pool_serial::images) == 3U
              && std::to_underlying(Pool_serial::lists) == 4U && std::to_underlying(Pool_serial::hosts) == 5U);

constexpr std::array<Releaser, 5> releasers{
    [](rasm_rhino_session& session, rasm_rhino_handle handle) { return session.document->release(handle); },
    [](rasm_rhino_session& session, rasm_rhino_handle handle) { return session.events->release(handle); },
    [](rasm_rhino_session& session, rasm_rhino_handle handle) { return session.viewport->images.remove(handle); },
    [](rasm_rhino_session& session, rasm_rhino_handle handle) { return scene::release(*session.scene, handle); },
    [](rasm_rhino_session& session, rasm_rhino_handle handle) { return scene::release(*session.scene, handle); },
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto session_of(const ON_UUID& product) -> std::reference_wrapper<rasm_rhino_session> {
    const auto shared = std::make_shared<rasm_rhino_session>();
    shared->widgets = std::make_shared<widgets::State>(product);
    shared->grips = std::make_shared<grips::State>(product);
    shared->document = std::make_unique<document::State>(document::State{.pick_filters{std::to_underlying(Pool_serial::pick_filters)}});
    shared->ui = std::make_shared<ui::State>();
    shared->events = std::make_unique<events::State>(product, std::to_underlying(Pool_serial::watchers));
    shared->viewport = std::make_shared<viewport::State>(viewport::State{.images{std::to_underlying(Pool_serial::images)}});
    shared->scene = std::make_shared<scene::State>(shared->viewport, std::to_underlying(Pool_serial::lists), std::to_underlying(Pool_serial::hosts));
    shared->self = shared;
    return std::ref(*shared);
}

auto open_session(std::uint64_t interface_digest, const ON_UUID& product) -> std::expected<std::reference_wrapper<rasm_rhino_session>, Refusal> {
    return all(require(pthread_main_np() != 0 && ::RhinoIsMainThread(), Refusal::declined),
               require(interface_digest == RASM_RHINO_INTERFACE_DIGEST && RhinoSdkVersion() == RHINO_SDK_VERSION && RhinoSdkServiceRelease() >= RHINO_SDK_SERVICE_RELEASE, Refusal::unsupported),
               require(!ON_UuidIsNil(product), Refusal::invalid))
        .and_then([] { return Protected_region::prepare(); })
        .transform([&product] { return session_of(product); });
}

auto release_handle(rasm_rhino_session& session, rasm_rhino_handle handle) -> std::expected<void, Refusal> {
    return require(handle.pool >= 1U && handle.pool <= releasers.size(), Refusal::mismatched).and_then([&session, handle] { return releasers[handle.pool - 1U](session, handle); });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_open(uint64_t interface_digest, rasm_rhino_uuid product, rasm_rhino_session* _Nullable* _Nonnull session) noexcept {
    return boundary(borrowed(session), [interface_digest, product] { return open_session(interface_digest, std::bit_cast<ON_UUID>(product)); });
}

extern "C" void rasm_rhino_close(rasm_rhino_session* _Nullable session) noexcept {
    contain([session] {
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
