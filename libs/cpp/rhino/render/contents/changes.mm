#include <cstdint>
#include <expected>
#include <memory>

#include "rhino/render/state.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/handles.h"
#include "rhino/values/objects.hpp"

namespace rhino::render {

// --- [SERVICES] ------------------------------------------------------------------------

State::State(std::uint32_t first_pool)
    : pauses_{first_pool} {}

State::~State() = default;

auto State::pause(std::int32_t expected_changes, bool wait_cursor) -> std::expected<rasm_rhino_handle, values::Rhino_error> {
    return values::all(values::require(values::on_main_thread(), values::Rhino_error::declined), values::require(expected_changes >= -1, values::Rhino_error::out_of_range)).and_then([&] {
        return pauses_.add([&](rasm_rhino_handle) { return std::make_unique<CRhRdkDisplayUpdate>(expected_changes, wait_cursor); });
    });
}

auto State::release(rasm_rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> {
    return handle.pool != pauses_.serial() ? std::expected<void, values::Rhino_error>{std::unexpect, values::Rhino_error::mismatched}
                                           : values::require(::RhinoIsMainThread(), values::Rhino_error::declined).and_then([&] { return pauses_.remove(handle); });
}

}
