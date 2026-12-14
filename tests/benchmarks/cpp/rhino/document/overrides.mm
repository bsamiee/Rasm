#include <benchmark/state.h>

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <ranges>

#include "../runtime.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "rhino/document/document.h"

namespace rasm::bench::document {

[[gnu::aligned(128)]] auto overrides(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    with_curves(state, count, [&](CRhinoDoc& doc, auto serial, const auto& curves, const auto& ids) {
        const bool populated = std::ranges::all_of(curves, [&](const CRhinoObject* curve) {
            auto attributes = curve->Attributes();
            const auto status = rasm_rhino_document_override_write(&attributes, ids.front(), ids.back());
            return status == rasm_rhino_status_done && doc.ModifyObjectAttributes(CRhinoObjRef{curve}, attributes, true);
        });
        verify_oracle(state, populated, "could not apply per-viewport material overrides");
        const auto last = measure(state, [&] {
            std::size_t rows{};
            const auto status = rasm_rhino_document_overrides_read(
                serial, ids.data(), ids.size(), &rows, [](void* context, const rasm_rhino_override*, std::size_t length) { *static_cast<std::size_t*>(context) = length; });
            return status == rasm_rhino_status_done && rows == ids.size();
        });
        verify_oracle(state, last, "override enumeration lost object materials");
        processed(state, count, static_cast<std::int64_t>(count * (sizeof(rasm_rhino_uuid) + sizeof(rasm_rhino_override))));
    });
}

}
