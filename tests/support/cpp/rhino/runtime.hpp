#pragma once

#include <benchmark/state.h>

#include <algorithm>
#include <concepts>
#include <cstdint>
#include <memory>
#include <optional>

#include "bench/oracle.hpp"
#include "rhino/geometry_kernel.hpp"
#include "rhino/headless_document.hpp"
#include "rhino/session/library.h"
#include "rhino/values/errors.h"

namespace bench {

// --- [MODELS] --------------------------------------------------------------------------

template <auto Close>
struct Releases {
    static auto operator()(auto* held) noexcept -> void { Close(held); }
};

struct Session {
    test::Geometry_kernel kernel;
    std::unique_ptr<rhino_session, Releases<rhino_close>> held;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto open_session() -> std::optional<Session> {
    constexpr rhino_uuid product{.data1 = 0x395173BEU, .data2 = 0xE221U, .data3 = 0x45F3U, .data4 = {0x85U, 0x31U, 0x2AU, 0x0BU, 0x68U, 0xC9U, 0xD1U, 0x04U}};
    Session session;
    const bool opened = rhino_interface_verify(RHINO_INTERFACE_DIGEST) == rhino_status_done && rhino_open(product, std::out_ptr(session.held)) == rhino_status_done;
    return opened ? std::optional<Session>{std::move(session)} : std::nullopt;
}

inline auto with_document(benchmark::State& state, std::invocable<CRhinoDoc&, std::uint32_t> auto work) -> void {
    const test::Headless_document opened;
    const auto headless = opened.ready() ? std::optional<CRhinoDoc&>{*opened.document} : std::nullopt;
    verify_oracle(state, headless.has_value(), "Rhino opened no headless document, as no Rhino runs this process");
    std::ranges::for_each(headless, [&](CRhinoDoc& document) { work(document, opened.ownership.get()); });
}

}
