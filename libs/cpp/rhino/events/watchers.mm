#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "rhino/events/events.h"
#include "rhino/events/state.hpp"
#include "rhino/events/watcher.hpp"
#include "rhino/runtime/boundary.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::events {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto factory_for(rasm_rhino_event_kind kind) -> std::expected<Watcher_factory, Refusal> {
    for (const auto lookup : {&classic_factory, &notification_factory, &rdk_factory}) {
        if (const std::optional<Watcher_factory> found = lookup(kind)) {
            return *found;
        }
    }
    return std::unexpected{Refusal::invalid};
}

}

// --- [SERVICES] ------------------------------------------------------------------------

Watcher::~Watcher() = default;

State::State(const ON_UUID& product, std::uint32_t serial)
    : product_{product}, subscriptions_{serial} {}

State::~State() {
    for (const auto entry : subscriptions_.entries()) {
        watchers_[entry.value.get()]->detach();
    }
}

auto State::watch(rasm_rhino_event_kind kind, rasm_rhino_headless_flags headless, const ON_UUID& subject, rasm_rhino_event_watcher_callbacks callbacks) -> std::expected<rasm_rhino_handle, Refusal> {
    return all(enumerator_of(kind), flag_set_of(headless))
        .and_then([this, kind, headless] -> std::expected<std::size_t, Refusal> {
            const Watch watch{
                .product = product_,
                .kind = kind,
                .headless_documents = magic_enum::enum_flags_test(headless, rasm_rhino_headless_flags_documents),
                .headless_application = magic_enum::enum_flags_test(headless, rasm_rhino_headless_flags_application),
            };
            const auto idle = std::ranges::find_if(watchers_, [&watch](const std::shared_ptr<Watcher>& watcher) { return watcher->idle_for(watch); });
            if (idle != watchers_.end()) {
                return static_cast<std::size_t>(idle - watchers_.begin());
            }
            return factory_for(kind).and_then([this, &watch](Watcher_factory start) {
                watchers_.reserve(watchers_.size() + 1U);
                return start(watch).transform([this](std::shared_ptr<Watcher> started) {
                    watchers_.push_back(std::move(started));
                    return watchers_.size() - 1U;
                });
            });
        })
        .and_then([this, &subject, callbacks](std::size_t index) {
            return subscriptions_.add([this, &subject, callbacks, index](rasm_rhino_handle) { return watchers_[index]->attach(callbacks, subject).transform([index] { return index; }); });
        });
}

auto State::release(rasm_rhino_handle handle) -> std::expected<void, Refusal> {
    return subscriptions_.take(handle).transform([this](std::size_t index) { watchers_[index]->detach(); });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_events_watcher_register(rasm_rhino_session* session,
                                                                rasm_rhino_event_kind kind,
                                                                rasm_rhino_headless_flags headless,
                                                                rasm_rhino_uuid subject,
                                                                rasm_rhino_event_watcher_callbacks callbacks,
                                                                rasm_rhino_handle* handle) noexcept {
    return boundary(borrowed(handle), [session, kind, headless, subject, callbacks] {
        return present(session, Refusal::invalid).and_then([kind, headless, subject, callbacks](rasm_rhino_session& held) {
            return held.events->watch(kind, headless, std::bit_cast<ON_UUID>(subject), callbacks);
        });
    });
}

}
