#include "rhino/modeling/curves/overlaps.h"

#include <rhinoSdkOverlap.h>

#include <algorithm>
#include <bit>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <vector>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::modeling {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr values::Correspondence overlap_modes{
    values::Row{.encoded = rasm_rhino_overlap_mode_whole_curves, .decoded = RhinoOverlapMode::WholeCurves},
    values::Row{.encoded = rasm_rhino_overlap_mode_segments, .decoded = RhinoOverlapMode::Segments},
    values::Row{.encoded = rasm_rhino_overlap_mode_partial, .decoded = RhinoOverlapMode::Partial}
};

// --- [MODELS] --------------------------------------------------------------------------

struct Fate_rows {
    std::vector<rasm_rhino_component_index> segments;
    std::unique_ptr<ON_Curve> replacement;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto overlaps(const ON_SimpleArray<const ON_Geometry*>& geometries, const rasm_rhino_overlap& options, const rasm_rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    const ON_SimpleArray<const ON_Geometry*> unlocked;
    const auto* const locked = static_cast<const ON_SimpleArray<const ON_Geometry*>*>(options.locked);
    values::Cancellation cancellation{options.cancellation};
    return values::build_from(
        [&](const ON_Plane& plane, double tolerance, RhinoOverlapMode mode) {
            const auto stop = cancellation.terminator();
            auto* const cancel = stop ? &*stop : nullptr;
            ON_ClassArray<CRhinoOverlapFate> fates;
            const bool found = RhinoGetOverlaps(geometries, plane, tolerance, mode, locked == nullptr ? unlocked : *locked, options.locked_alone, fates, cancel);
            return values::require(!ON_Terminator::TerminationRequested(cancel), values::Rhino_error::declined).transform([&] {
                const auto overlapped = fates | std::views::take(found ? fates.Count() : 0);
                auto held = overlapped | std::views::transform([](const CRhinoOverlapFate& fate) {
                    return Fate_rows{
                        .segments = fate.m_dead_segments | std::views::transform([](const ON_COMPONENT_INDEX& index) static {
                            return std::bit_cast<rasm_rhino_component_index>(index);
                        }) | std::ranges::to<std::vector>(),
                        .replacement = std::unique_ptr<ON_Curve>{values::borrowed(fate.Replacement()).transform(&ON_Curve::DuplicateCurve).value_or(nullptr)}
                    };
                }) | std::ranges::to<std::vector>();
                values::deliver(receiver,
                    std::views::zip_transform(
                        [](const CRhinoOverlapFate& fate, const Fate_rows& rows) static {
                            return rasm_rhino_overlap_fate{
                                .segments = rows.segments.data(),
                                .segment_count = rows.segments.size(),
                                .replacement = rows.replacement.get(),
                                .object = fate.m_object_index,
                                .entire = fate.m_entire,
                                .reserved = {}
                            };
                        },
                        overlapped,
                        held)
                        | std::ranges::to<std::vector>());
                std::ranges::for_each(held, [](Fate_rows& rows) static { const auto* const _ = rows.replacement.release(); });
            });
        },
        values::plane_of(options.plane),
        values::positive(options.tolerance),
        overlap_modes.decode(options.mode));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_overlaps_read(const void* geometries, const rasm_rhino_overlap* options, rasm_rhino_rows fates) noexcept {
    return values::boundary(std::bind_back(overlaps, fates), values::borrowed(static_cast<const ON_SimpleArray<const ON_Geometry*>*>(geometries)), values::borrowed(options));
}

}
