#pragma once

#include <benchmark/state.h>

#include <algorithm>
#include <bit>
#include <cstdint>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "bench/oracle.hpp"
#include "rhino/headless_document.hpp"
#include "rhino/session/library.h"
#include "rhino/values/errors.h"
#include "rhino/values/records.h"

namespace rasm::bench {

// --- [MODELS] --------------------------------------------------------------------------

template <auto Close>
struct Releases {
    static auto operator()(auto* held) noexcept -> void { Close(held); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto open_session() -> std::unique_ptr<rhino_session, Releases<rhino_close>> {
    constexpr rhino_uuid product{.data1 = 0x395173BEU, .data2 = 0xE221U, .data3 = 0x45F3U, .data4 = {0x85U, 0x31U, 0x2AU, 0x0BU, 0x68U, 0xC9U, 0xD1U, 0x04U}};
    std::unique_ptr<rhino_session, Releases<rhino_close>> session;
    const bool opened = rhino_interface_verify(RHINO_INTERFACE_DIGEST) == rhino_status_done && rhino_open(product, std::out_ptr(session)) == rhino_status_done;
    return opened ? std::move(session) : nullptr;
}

inline auto with_document(benchmark::State& state, auto work) -> void {
    const test::Headless_document opened;
    const auto headless = opened.ready() ? std::optional<CRhinoDoc&>{*opened.document} : std::nullopt;
    verify_oracle(state, headless.has_value(), "Rhino could not open a headless document");
    std::ranges::for_each(headless, [&](CRhinoDoc& document) { work(document, opened.ownership.get()); });
}

inline auto with_curves(benchmark::State& state, std::uint32_t count, auto work) -> void {
    with_document(state, [&](CRhinoDoc& doc, std::uint32_t serial) {
        auto objects = std::views::indices(count) | std::views::transform([&](auto index) {
            const auto row = index / 64U;
            const ON_3dPoint start{2.5 * (index % 64U), 3.0 * row, 0.25 * (index % 7U)};
            return doc.AddCurveObject(ON_Line{start, start + ON_3dVector{1.0, 2.0, 0.75}});
        }) | std::ranges::to<std::vector>();
        const auto accepted = std::ranges::contains(objects, nullptr) ? std::nullopt : std::optional{std::move(objects)};
        verify_oracle(state, accepted.has_value(), "Rhino refused one or more model curves");
        std::ranges::for_each(accepted, [&](const auto& curves) {
            const auto ids = curves | std::views::transform([](const auto* object) { return std::bit_cast<rhino_uuid>(object->ModelObjectId()); }) | std::ranges::to<std::vector>();
            work(doc, serial, curves, ids);
        });
    });
}

}
