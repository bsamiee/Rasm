#pragma once

#include <benchmark/state.h>
#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <bit>
#include <cstdint>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "bench/oracle.hpp"
#include "rhino/session/library.h"
#include "rhino/values/errors.h"
#include "rhino/values/handles.h"
#include "rhino/values/objects.h"

namespace rasm::bench {

// --- [MODELS] --------------------------------------------------------------------------

template <auto Close>
struct Releases {
    static auto operator()(auto* held) noexcept -> void { Close(held); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto open_session() -> std::unique_ptr<rasm_rhino_session, Releases<rasm_rhino_close>> {
    constexpr rasm_rhino_uuid product{.data1 = 0x395173BEU, .data2 = 0xE221U, .data3 = 0x45F3U, .data4 = {0x85U, 0x31U, 0x2AU, 0x0BU, 0x68U, 0xC9U, 0xD1U, 0x04U}};
    std::unique_ptr<rasm_rhino_session, Releases<rasm_rhino_close>> session;
    const bool opened = rasm_rhino_interface_verify(RASM_RHINO_INTERFACE_DIGEST) == rasm_rhino_status_done && rasm_rhino_open(product, std::out_ptr(session)) == rasm_rhino_status_done;
    return opened ? std::move(session) : nullptr;
}

inline auto with_document(benchmark::State& state, auto work) -> void {
    CRhinoCreateDocumentOptions options;
    options.SetCreateDefaultViews(false);
    options.SetCreateHeadless(true);
    const auto serial = CRhinoDoc::CreateDocument(L"", &options);
    const auto cleanup = boost::scope::make_scope_exit([serial] { CRhinoDoc::CloseDocument(serial); }, serial != CRhinoDoc::NullRuntimeSerialNumber);
    auto* const found = CRhinoDoc::FromRuntimeSerialNumber(serial);
    const auto headless = found != nullptr && found->IsHeadless() ? std::optional<CRhinoDoc&>{*found} : std::nullopt;
    verify_oracle(state, headless.has_value(), "Rhino could not open a headless document");
    std::ranges::for_each(headless, [&](CRhinoDoc& document) { work(document, serial); });
}

inline auto with_curves(benchmark::State& state, std::uint32_t count, auto work) -> void {
    with_document(state, [&](CRhinoDoc& doc, std::uint32_t serial) {
        const auto objects = std::views::indices(count) | std::views::transform([&](auto index) {
            const auto row = index / 64U;
            const ON_3dPoint start{2.5 * (index % 64U), 3.0 * row, 0.25 * (index % 7U)};
            return doc.AddCurveObject(ON_Line{start, start + ON_3dVector{1.0, 2.0, 0.75}});
        }) | std::ranges::to<std::vector>();
        auto ids = objects | std::views::filter([](const auto* object) { return object != nullptr; }) | std::views::transform([](const auto* object) {
            return std::bit_cast<rasm_rhino_uuid>(object->ModelObjectId());
        }) | std::ranges::to<std::vector>();
        const auto accepted = ids.size() == count ? std::optional{std::move(ids)} : std::nullopt;
        verify_oracle(state, accepted.has_value(), "Rhino refused one or more model curves");
        std::ranges::for_each(accepted, [&](const auto& identifiers) { work(doc, serial, objects, identifiers); });
    });
}

}
