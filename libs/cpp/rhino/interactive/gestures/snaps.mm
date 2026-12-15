#include "rhino/interactive/gestures/snaps.h"

#include <bit>
#include <cstdint>
#include <expected>
#include <optional>

#include "rhino/interactive/lists/motions.h"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::interactive::gestures {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Elevator_reader : CRhinoGetPoint {
    using CRhinoGetPoint::InElevatorMode;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto snap_of(CRhinoGetPoint& getter) -> std::expected<rasm_rhino_snap, values::Rhino_error> {
    const CRhinoSnapEvent& event = getter.SnapEvent();
    ON_Line locked;
    int tab_mode{};
    const bool tab_locked = getter.GetTabModeSettings(&tab_mode, &locked) && tab_mode != 0 && locked.IsValid();
    ON_Line elevator;
    const bool elevating = (getter.*&Elevator_reader::InElevatorMode)(elevator) && elevator.IsValid();
    CRhinoObjRef picked;
    double edge_parameter{};
    const ON_BrepTrim* trim{};
    const auto edge = values::borrowed(getter.PointOnObject(picked) ? getter.PointOnEdge(&edge_parameter, trim) : nullptr);
    const auto line = [](const ON_Line& held) { return rasm_rhino_line{.from = std::bit_cast<rasm_rhino_point>(held.from), .to = std::bit_cast<rasm_rhino_point>(held.to)}; };
    return values::require(event.m_snap_mode != CRhinoAppSettings::os_none || event.m_bInferred || tab_locked || edge || elevating, values::Rhino_error::declined).transform([&] {
        return rasm_rhino_snap{
            .point = std::bit_cast<rasm_rhino_point>(event.m_snap___point),
            .near_point = std::bit_cast<rasm_rhino_point>(event.m_near_point),
            .on = values::component_of(event.m_objref),
            .across = values::component_of(event.m_second_objref),
            .edge =
                edge.transform([&picked](const ON_BrepEdge& held) {
                        return rasm_rhino_object_component{.object = values::component_of(picked).object, .component = std::bit_cast<rasm_rhino_component_index>(held.ComponentIndex())};
                    })
                    .value_or(rasm_rhino_object_component{}),
            .locked = tab_locked ? line(locked) : rasm_rhino_line{},
            .elevator = elevating ? line(elevator) : rasm_rhino_line{},
            .parameter = event.m_snap_t,
            .near_parameter = event.m_near_t,
            .edge_parameter = edge_parameter,
            .mode = static_cast<std::uint32_t>(event.m_snap_mode),
            .secondary = event.SecondarySnapModes(),
            .trim = edge.and_then([trim](const ON_BrepEdge&) { return values::borrowed(trim); }).transform([](const ON_BrepTrim& held) { return held.m_trim_index; }).value_or(-1),
            .added_point = event.m_snap_point_index,
            .smart_point = event.m_smart_point_index,
            .inference = static_cast<rasm_rhino_inference_flags>(event.m_type),
            .construction = event.m_bConstructionPointSnap,
            .inferred = event.m_bInferred,
            .tab_locked = tab_locked,
            .elevating = elevating,
            .reserved = {}
        };
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_snap_read(void* getter, rasm_rhino_snap* snap) noexcept {
    return values::boundary(values::borrowed(snap), snap_of, values::borrowed(static_cast<CRhinoGetPoint*>(getter)));
}

}
