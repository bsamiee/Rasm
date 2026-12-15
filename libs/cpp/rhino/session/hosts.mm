#include "rhino/session/hosts.h"

#include <bit>
#include <cstdint>
#include <expected>
#include <functional>
#include <utility>

#include "rhino/interactive/hosts/dispatch.hpp"
#include "rhino/interactive/hosts/hosts.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/session/session.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::session {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Work>
auto on_main(Work work) {
    return [work = std::move(work)](rasm_rhino_session& held, auto&... lent) {
        return values::require(values::on_main_thread(), values::Rhino_error::declined).and_then([&] { return std::invoke(work, *held.interactive, lent...); });
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_host_add(rasm_rhino_session* session, rasm_rhino_handle list, const rasm_rhino_host* host, rasm_rhino_handle* handle) noexcept {
    const auto now = interactive::scene::Clock::now();
    return entry(session_key_of(session),
        values::borrowed(handle),
        on_main([list, now](interactive::State& held, const rasm_rhino_host& described) { return interactive::hosts::add(held, list, described, now); }),
        values::borrowed(host));
}

extern "C" rasm_rhino_status rasm_rhino_host_rebind(rasm_rhino_session* session, rasm_rhino_handle host, rasm_rhino_uuid from, rasm_rhino_uuid to) noexcept {
    return entry(
        session_key_of(session), on_main([host, from, to](interactive::State& held) { return interactive::hosts::rebind(held, host, std::bit_cast<ON_UUID>(from), std::bit_cast<ON_UUID>(to)); }));
}

extern "C" rasm_rhino_status rasm_rhino_host_focus(rasm_rhino_session* session, uint32_t document) noexcept {
    const auto now = interactive::scene::Clock::now();
    return entry(session_key_of(session), on_main([document, now](interactive::State& held) { return interactive::hosts::focus(held, document, now); }));
}

extern "C" rasm_rhino_status rasm_rhino_host_widgets_read(rasm_rhino_session* session, rasm_rhino_object object, rasm_rhino_rows handles) noexcept {
    return entry(session_key_of(session), on_main([object, handles](interactive::State& held) {
        return values::object_of(object).transform([&](const CRhinoObject& found) { values::deliver(handles, interactive::hosts::widgets_of(held, found)); });
    }));
}

}
