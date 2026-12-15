#include <benchmark/state.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <vector>

#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "rhino/document/document.h"
#include "rhino/runtime.hpp"

namespace rasm::bench::document {

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto overrides_read(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    with_curves(state, count, [&](CRhinoDoc& doc, auto serial, const auto& curves, const auto& ids) {
        const bool populated = std::ranges::all_of(curves, [&](const CRhinoObject* curve) {
            auto attributes = curve->Attributes();
            const auto status = rasm_rhino_document_override_write(&attributes, ids.front(), ids.back());
            return status == rasm_rhino_status_done && doc.ModifyObjectAttributes(CRhinoObjRef{curve}, attributes, true);
        });
        verify_oracle(state, populated, "could not apply per-viewport material overrides");
        const auto expected = ids
                              | std::views::transform([&ids](const rasm_rhino_uuid& id) { return rasm_rhino_override{.object_id = id, .viewport = ids.front(), .material = ids.back()}; })
                              | std::ranges::to<std::vector>();
        const auto delivered = measure(state, [&] {
            std::uint64_t rows{};
            const auto status = rasm_rhino_document_overrides_read(serial, ids.data(), ids.size(), &rows, [](void* context, const rasm_rhino_override* found, std::size_t length) {
                *static_cast<std::uint64_t*>(context) = digest(std::views::counted(found, static_cast<std::ptrdiff_t>(length)));
            });
            return status == rasm_rhino_status_done ? rows : std::uint64_t{};
        });
        verify_oracle(state, digest(expected), delivered);
        processed(state, count, count * (sizeof(rasm_rhino_uuid) + sizeof(rasm_rhino_override)));
    });
}

}
