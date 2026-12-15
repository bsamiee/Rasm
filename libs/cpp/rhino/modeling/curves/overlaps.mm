#include "rhino/modeling/curves/overlaps.h"

#include <rhinoSdkOverlap.h>

#include <algorithm>
#include <expected>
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

// --- [OPERATIONS] ----------------------------------------------------------------------

auto overlaps(const ON_SimpleArray<const ON_Geometry*>& geometries,
    const ON_Plane& plane,
    double tolerance,
    RhinoOverlapMode mode,
    const ON_SimpleArray<const ON_Geometry*>& locked,
    bool locked_alone,
    values::Cancellation& cancellation,
    const rasm_rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    const auto asked = cancellation.terminator();
    auto* const cancel = asked ? &*asked : nullptr;
    ON_ClassArray<CRhinoOverlapFate> fates;
    const bool found = RhinoGetOverlaps(geometries, plane, tolerance, mode, locked, locked_alone, fates, cancel);
    return values::require(!ON_Terminator::TerminationRequested(cancel), values::Rhino_error::declined).transform([&] {
        const auto overlapped = fates | std::views::take(found ? fates.Count() : 0);
        auto replacements = overlapped | std::views::transform([](const CRhinoOverlapFate& fate) {
            return std::unique_ptr<ON_Curve>{values::borrowed(fate.Replacement()).transform(&ON_Curve::DuplicateCurve).value_or(nullptr)};
        }) | std::ranges::to<std::vector>();
        const auto rows = std::views::zip_transform(
                              [](const CRhinoOverlapFate& fate, const std::unique_ptr<ON_Curve>& replacement) {
                                  const void* const segments = fate.m_dead_segments.Array();
                                  return rasm_rhino_overlap_fate{
                                      .segments = static_cast<const rasm_rhino_component_index*>(segments),
                                      .segment_count = fate.m_dead_segments.UnsignedCount(),
                                      .replacement = replacement.get(),
                                      .object = fate.m_object_index,
                                      .entire = fate.m_entire,
                                      .reserved = {}
                                  };
                              },
                              overlapped,
                              replacements)
                          | std::ranges::to<std::vector>();
        values::deliver(receiver, rows);
        std::ranges::for_each(replacements, [](std::unique_ptr<ON_Curve>& replacement) { const auto* const _ = replacement.release(); });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_overlaps_read(const void* geometries, const rasm_rhino_overlap* options, rasm_rhino_rows fates) noexcept {
    return values::boundary(
        [fates](const ON_SimpleArray<const ON_Geometry*>& subjects, const rasm_rhino_overlap& stated) {
            const ON_SimpleArray<const ON_Geometry*> unlocked;
            const auto* const locked = static_cast<const ON_SimpleArray<const ON_Geometry*>*>(stated.locked);
            values::Cancellation cancellation{stated.cancellation};
            return values::build_from(
                [&](const ON_Plane& plane, double tolerance, RhinoOverlapMode mode) {
                    return overlaps(subjects, plane, tolerance, mode, locked == nullptr ? unlocked : *locked, stated.locked_alone, cancellation, fates);
                },
                values::plane_of(stated.plane),
                values::positive(stated.tolerance),
                overlap_modes.decode(stated.mode));
        },
        values::borrowed(static_cast<const ON_SimpleArray<const ON_Geometry*>*>(geometries)),
        values::borrowed(options));
}

}
