#include <benchmark/state.h>

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <vector>

#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "rhino/document/objects/attributes.h"
#include "rhino/runtime.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/objects.h"
#include "rhino/values/rows.h"

namespace rasm::bench::document {

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto overrides_read(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    with_curves(state, count, [&](CRhinoDoc& doc, auto serial, const auto& curves, const auto& ids) {
        ON_DisplayMaterialRef reference;
        reference.m_viewport_id = std::bit_cast<ON_UUID>(ids.front());
        reference.m_display_material_id = std::bit_cast<ON_UUID>(ids.back());
        const bool populated = std::ranges::all_of(curves, [&](const CRhinoObject* curve) {
            auto attributes = curve->Attributes();
            return attributes.AddDisplayMaterialRef(reference) && doc.ModifyObjectAttributes(CRhinoObjRef{curve}, attributes, true);
        });
        verify_oracle(state, populated, "could not apply per-viewport material overrides");
        const auto expected = ids
                              | std::views::transform([&ids](const rasm_rhino_uuid& id) { return rasm_rhino_override{.object_id = id, .viewport = ids.front(), .material = ids.back()}; })
                              | std::ranges::to<std::vector>();
        const auto delivered = measure(state, [&] {
            std::uint64_t rows{};
            const rasm_rhino_rows receiver{.context = &rows, .receive = [](void* context, const void* found, std::size_t length) {
                                               *static_cast<std::uint64_t*>(context) = digest(std::views::counted(static_cast<const rasm_rhino_override*>(found), static_cast<std::ptrdiff_t>(length)));
                                           }};
            const auto status = rasm_rhino_overrides_read(serial, ids.data(), ids.size(), receiver);
            return status == rasm_rhino_status_done ? rows : std::uint64_t{};
        });
        verify_oracle(state, digest(expected), delivered);
        processed(state, count, count * (sizeof(rasm_rhino_uuid) + sizeof(rasm_rhino_override)));
    });
}

}
