#pragma once

#include <benchmark/state.h>
#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <bit>
#include <cstdint>
#include <memory>
#include <optional>
#include <ranges>
#include <vector>

#include "bench/oracle.hpp"
#include "rhino/core/runtime.h"

namespace rasm::bench {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto open_session() {
    constexpr rasm_rhino_uuid product{.data1 = 0x395173BEU, .data2 = 0xE221U, .data3 = 0x45F3U, .data4 = {0x85U, 0x31U, 0x2AU, 0x0BU, 0x68U, 0xC9U, 0xD1U, 0x04U}};
    rasm_rhino_session* raw{};
    const auto status = rasm_rhino_open(RASM_RHINO_INTERFACE_DIGEST, product, &raw);
    return std::unique_ptr<rasm_rhino_session, decltype(&rasm_rhino_close)>{status == rasm_rhino_status_done ? raw : nullptr, rasm_rhino_close};
}

inline auto with_document(benchmark::State& state, auto work) -> void {
    CRhinoCreateDocumentOptions options;
    options.SetCreateDefaultViews(false);
    options.SetCreateHeadless(true);
    const auto serial = CRhinoDoc::CreateDocument(L"", &options);
    const auto cleanup = boost::scope::make_scope_exit([serial] { CRhinoDoc::CloseDocument(serial); }, serial != CRhinoDoc::NullRuntimeSerialNumber);
    auto* const doc = CRhinoDoc::FromRuntimeSerialNumber(serial);
    verify_oracle(state, doc != nullptr && doc->IsHeadless(), "Rhino could not open a headless document");
    std::ranges::for_each(state.skipped() ? std::nullopt : std::optional<CRhinoDoc&>{*doc}, [&](auto& document) { work(document, serial); });
}

inline auto with_curves(benchmark::State& state, std::uint32_t count, auto work) -> void {
    with_document(state, [&](CRhinoDoc& doc, std::uint32_t serial) {
        const auto objects = std::views::indices(count) | std::views::transform([&](auto index) {
            const ON_3dPoint start{2.5 * (index % 64U), 3.0 * (index / 64U), 0.25 * (index % 7U)};
            return doc.AddCurveObject(ON_Line{start, start + ON_3dVector{1.0, 2.0, 0.75}});
        }) | std::ranges::to<std::vector>();
        const auto ids = objects | std::views::filter([](const auto* object) { return object != nullptr; }) | std::views::transform([](const auto* object) {
            return std::bit_cast<rasm_rhino_uuid>(object->ModelObjectId());
        }) | std::ranges::to<std::vector>();
        verify_oracle(state, ids.size() == count, "Rhino refused one or more model curves");
        std::ranges::for_each(state.skipped() ? std::nullopt : std::optional{serial}, [&](auto number) { work(doc, number, objects, ids); });
    });
}

}
