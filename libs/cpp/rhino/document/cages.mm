#include <rasm/rhino/cages.h>
#include <stdckdint.h>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <type_traits>
#include <vector>

#include "../scripting/documents.hpp"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace rasm::rhino {

namespace {

constexpr int cage_varient = 3;
constexpr int cv_size = static_cast<int>(sizeof(ON_3dPoint) / sizeof(double));
constexpr int directions = static_cast<int>(std::extent_v<decltype(RasmRhinoCageStructure::order)>);

}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace rasm::rhino {

namespace {

// --- [CAGES]

auto cage_of(const RasmRhinoCage& box) -> std::expected<ON_NurbsCage, Refusal> {
    const auto [order0, order1, order2] = std::to_array(box.structure.order);
    const auto [count0, count1, count2] = std::to_array(box.structure.cv_count);
    const auto corners = std::bit_cast<std::array<ON_3dPoint, std::extent_v<decltype(box.box_corners)>>>(box.box_corners);
    int cv_capacity{};
    if (ckd_mul(&cv_capacity, cv_size, count0) || ckd_mul(&cv_capacity, cv_capacity, count1) || ckd_mul(&cv_capacity, cv_capacity, count2)) {
        return std::unexpected{Refusal::Outside};
    }
    ON_NurbsCage cage;
    return cage.Create(corners.data(), order0, order1, order2, count0, count1, count2) ? std::expected<ON_NurbsCage, Refusal>{cage} : std::unexpected{Refusal::Invalid};
}

auto cage_object_of(const RasmRhinoObject& object) -> std::expected<std::reference_wrapper<const CRhinoCageObject>, Refusal> {
    return object_of(object).and_then([](const CRhinoObject& found) { return cast<CRhinoCageObject>(found); });
}

auto grid_of(const ON_NurbsCage& cage) -> std::vector<std::array<int, 3>> {
    return std::views::iota(0, cage.CVCount(0)) | std::views::transform([&cage](int cv_index0) {
               return std::views::iota(0, cage.CVCount(1)) | std::views::transform([&cage, cv_index0](int cv_index1) {
                          return std::views::iota(0, cage.CVCount(2)) | std::views::transform([cv_index0, cv_index1](int cv_index2) { return std::array{cv_index0, cv_index1, cv_index2}; });
                      })
                      | std::views::join;
           })
           | std::views::join | std::ranges::to<std::vector>();
}

auto add_cage(CRhinoDoc& document, const ON_NurbsCage& cage) -> std::expected<RasmRhinoUuid, Refusal> {
    auto placed = std::make_unique<CRhinoCageObject>(document.DefaultObjectAttributes());
    if (!placed->SetCage(cage)) {
        return std::unexpected{Refusal::Invalid};
    }
    if (!document.AddObject(placed.get())) {
        return std::unexpected{Refusal::Declined};
    }
    return std::bit_cast<RasmRhinoUuid>(placed.release()->ModelObjectId());
}

auto replace_cage(CRhinoDoc& document, const RasmRhinoObject& object, const ON_NurbsCage& cage) -> std::expected<void, Refusal> {
    return cage_object_of(object).and_then([&document, &cage](const CRhinoCageObject& found) -> std::expected<void, Refusal> {
        auto replacement = std::make_unique<CRhinoCageObject>();
        if (!replacement->SetCage(cage)) {
            return std::unexpected{Refusal::Invalid};
        }
        if (!document.ReplaceObject(CRhinoObjRef{&found}, replacement.get())) {
            return std::unexpected{Refusal::Declined};
        }
        static_cast<void>(replacement.release());
        return {};
    });
}

auto read_cage(const CRhinoCageObject& object, ON_3dPointArray& points, ON_SimpleArray<double>& weights, ON_SimpleArray<double>& knots) -> std::expected<RasmRhinoCageStructure, Refusal> {
    const ON_NurbsCage* const held = object.Cage();
    if (held == nullptr) {
        return std::unexpected{Refusal::Missing};
    }
    const ON_NurbsCage& cage = *held;
    const auto grid = grid_of(cage);
    const auto located = grid | std::views::transform([&cage](const std::array<int, 3>& index) -> std::expected<ON_3dPoint, Refusal> {
                             const auto [cv_index0, cv_index1, cv_index2] = index;
                             ON_3dPoint point{};
                             return cage.GetCV(cv_index0, cv_index1, cv_index2, point) ? std::expected<ON_3dPoint, Refusal>{point} : std::unexpected{Refusal::Invalid};
                         })
                         | std::ranges::to<std::vector>();
    if (!std::ranges::all_of(located, [](const std::expected<ON_3dPoint, Refusal>& point) { return point.has_value(); })) {
        return std::unexpected{Refusal::Invalid};
    }
    for (const std::expected<ON_3dPoint, Refusal>& point : located) {
        points.Append(*point);
    }
    for (const auto& [cv_index0, cv_index1, cv_index2] : grid) {
        weights.Append(cage.Weight(cv_index0, cv_index1, cv_index2));
    }
    for (const int direction : std::views::iota(0, directions)) {
        for (const int index : std::views::iota(0, cage.KnotCount(direction))) {
            knots.Append(cage.Knot(direction, index));
        }
    }
    return RasmRhinoCageStructure{
        .order = {cage.Order(0), cage.Order(1), cage.Order(2)},
        .cv_count = {cage.CVCount(0), cage.CVCount(1), cage.CVCount(2)},
    };
}

// --- [CONTROLS]

auto morph_control_of(const RasmRhinoObject& control) -> std::expected<std::reference_wrapper<const CRhinoMorphControl>, Refusal> {
    return object_of(control).and_then([](const CRhinoObject& found) { return cast<CRhinoMorphControl>(found); });
}

auto create_control(const ON_NurbsCage& cage) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    auto control = std::make_unique<ON_MorphControl>();
    control->m_varient = cage_varient;
    control->m_nurbs_cage = cage;
    if (!ON_GetCageXform(cage, control->m_nurbs_cage0)) {
        return std::unexpected{Refusal::Invalid};
    }
    return control;
}

auto capture(const CRhinoMorphControl& control, const CRhinoObject& captive) -> std::expected<void, Refusal> {
    return RhinoCaptureObject(const_cast<CRhinoMorphControl*>(&control), const_cast<CRhinoObject*>(&captive)) ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Declined};
}

auto turn_on_captive_grips(const CRhinoMorphControl& control, const CRhinoObject& captive) -> std::expected<void, Refusal> {
    return RhinoTurnOnCaptiveGrips(&control, &captive) != nullptr ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Declined};
}

template <std::invocable<const CRhinoMorphControl&, const CRhinoObject&> Operation>
auto on_captive(const RasmRhinoObject& control, const RasmRhinoUuid& captive, Operation operation) -> std::expected<void, Refusal> {
    return morph_control_of(control).and_then([&control, &captive, &operation](const CRhinoMorphControl& found) {
        return object_of({.document = control.document, .id = captive}).and_then([&found, &operation](const CRhinoObject& held) { return operation(found, held); });
    });
}

auto control_of(const CRhinoObject& captive) -> std::expected<RasmRhinoUuid, Refusal> {
    const CRhinoMorphControl* const control = RhinoControlObject(&captive);
    return control == nullptr ? std::unexpected{Refusal::Missing} : std::expected<RasmRhinoUuid, Refusal>{std::bit_cast<RasmRhinoUuid>(control->ModelObjectId())};
}

auto read_captives(const CRhinoMorphControl& control, ON_SimpleArray<ON_UUID>& captives) -> void {
    ON_SimpleArray<const CRhinoObject*> found;
    const int count = RhinoGetCaptiveObjects(&control, found);
    for (const int index : std::views::iota(0, count)) {
        captives.Append(found[index]->ModelObjectId());
    }
}

}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

RasmRhinoStatus rasm_rhino_cage_add(uint32_t document, RasmRhinoCage cage, RasmRhinoUuid* _Nonnull id) noexcept {
    const auto added = rasm::rhino::cage_of(cage).and_then(
        [document](const ON_NurbsCage& built) { return rasm::rhino::document_of(document).and_then([&built](CRhinoDoc& found) { return rasm::rhino::add_cage(found, built); }); });
    return rasm::rhino::status_of(added, *id);
}

RasmRhinoStatus rasm_rhino_cage_replace(RasmRhinoObject object, RasmRhinoCage cage) noexcept {
    return rasm::rhino::status_of(rasm::rhino::cage_of(cage).and_then([&object](const ON_NurbsCage& built) {
        return rasm::rhino::document_of(object.document).and_then([&object, &built](CRhinoDoc& found) { return rasm::rhino::replace_cage(found, object, built); });
    }));
}

RasmRhinoStatus rasm_rhino_cage_read(RasmRhinoObject object, RasmRhinoCageStructure* _Nonnull structure, void* _Nonnull points, void* _Nonnull weights, void* _Nonnull knots) noexcept {
    const auto copied = rasm::rhino::cage_object_of(object).and_then([points, weights, knots](const CRhinoCageObject& found) {
        return rasm::rhino::read_cage(found, *static_cast<ON_3dPointArray*>(points), *static_cast<ON_SimpleArray<double>*>(weights), *static_cast<ON_SimpleArray<double>*>(knots));
    });
    return rasm::rhino::status_of(copied, *structure);
}

RasmRhinoStatus rasm_rhino_cage_create_control(RasmRhinoCage cage, void* _Nullable* _Nonnull control) noexcept {
    return rasm::rhino::status_of(rasm::rhino::cage_of(cage).and_then(rasm::rhino::create_control), *control);
}

RasmRhinoStatus rasm_rhino_cage_capture(RasmRhinoObject control, RasmRhinoUuid captive) noexcept { return rasm::rhino::status_of(rasm::rhino::on_captive(control, captive, rasm::rhino::capture)); }

RasmRhinoStatus rasm_rhino_cage_turn_on_captive_grips(RasmRhinoObject control, RasmRhinoUuid captive) noexcept {
    return rasm::rhino::status_of(rasm::rhino::on_captive(control, captive, rasm::rhino::turn_on_captive_grips));
}

RasmRhinoStatus rasm_rhino_cage_read_control(RasmRhinoObject captive, RasmRhinoUuid* _Nonnull control) noexcept {
    return rasm::rhino::status_of(rasm::rhino::object_of(captive).and_then(rasm::rhino::control_of), *control);
}

RasmRhinoStatus rasm_rhino_cage_read_captives(RasmRhinoObject control, void* _Nonnull captives) noexcept {
    return rasm::rhino::status_of(
        rasm::rhino::morph_control_of(control).transform([captives](const CRhinoMorphControl& found) { rasm::rhino::read_captives(found, *static_cast<ON_SimpleArray<ON_UUID>*>(captives)); }));
}
