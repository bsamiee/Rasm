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

// --- [OPERATIONS] ----------------------------------------------------------------------

auto session_of(const ON_UUID& product) -> std::reference_wrapper<rasm_rhino_session> {
    const auto [pick_filters, watchers, images, lists, hosts] = std::array{1U, 2U, 3U, 4U, 5U};
    const auto shared = std::make_shared<rasm_rhino_session>();
    shared->widgets = std::make_shared<widgets::State>(product);
    shared->grips = std::make_shared<grips::State>(product);
    shared->document = std::make_unique<document::State>(document::State{.pick_filters{pick_filters}});
    shared->ui = std::make_shared<ui::State>();
    shared->events = std::make_unique<events::State>(product, watchers);
    shared->viewport = std::make_shared<viewport::State>(viewport::State{.images{images}});
    shared->scene = std::make_shared<scene::State>(shared->viewport, lists, hosts);
    shared->self = shared;
    return std::ref(*shared);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_open(uint64_t interface_digest, rasm_rhino_uuid product, rasm_rhino_session* _Nullable* _Nonnull session) noexcept {
    return boundary(borrowed(session), [interface_digest, id = std::bit_cast<ON_UUID>(product)] {
        return all(require(pthread_main_np() != 0 && ::RhinoIsMainThread(), Refusal::declined),
                   require(interface_digest == RASM_RHINO_INTERFACE_DIGEST && RhinoSdkVersion() == RHINO_SDK_VERSION && RhinoSdkServiceRelease() >= RHINO_SDK_SERVICE_RELEASE, Refusal::unsupported),
                   require(!ON_UuidIsNil(id), Refusal::invalid))
            .and_then(Protected_region::prepare)
            .transform([&id] { return session_of(id); });
    });
}

extern "C" void rasm_rhino_close(rasm_rhino_session* _Nullable session) noexcept {
    contain([session] {
        return present(session, Refusal::missing)
            .and_then([](rasm_rhino_session& held) {
                return require(!held.closing.exchange(true, std::memory_order_acq_rel), Refusal::missing).transform([&held] { return std::exchange(held.self, nullptr); });
            })
            .transform(&Protected_region::end);
    });
}

// A pool refuses a handle of another as mismatched, so the next one is asked
extern "C" rasm_rhino_status rasm_rhino_release(rasm_rhino_session* session, rasm_rhino_handle handle) noexcept {
    const auto otherwise = [](auto release) static {
        return [release](Refusal refusal) { return refusal == Refusal::mismatched ? std::invoke(release) : std::expected<void, Refusal>{std::unexpect, refusal}; };
    };
    return boundary(
        [otherwise, handle](rasm_rhino_session& held) {
            return held.document->release(handle)
                .or_else(otherwise([&held, handle] { return held.events->release(handle); }))
                .or_else(otherwise([&held, handle] { return held.viewport->images.remove(handle); }))
                .or_else(otherwise([&held, handle] { return scene::release(*held.scene, handle); }));
        },
        borrowed(session));
}

}
