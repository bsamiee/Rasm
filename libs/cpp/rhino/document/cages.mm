#include <stdckdint.h>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <type_traits>
#include <utility>

#include "rhino/document/document.h"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::document {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr int cage_varient = 3;

// --- [MODELS] --------------------------------------------------------------------------

struct NurbsForm {
    RasmRhinoCageStructure structure;
    ON_SimpleArray<ON_3dPoint> points;
    ON_SimpleArray<double> weights;
    ON_SimpleArray<double> knots;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OBJECTS]

template <std::derived_from<CRhinoObject> Object>
auto derived_object_of(const RasmRhinoObject& object) -> std::expected<std::reference_wrapper<const Object>, Refusal> {
    return object_of(object).and_then([](const CRhinoObject& found) { return cast<Object>(found); });
}

template <std::derived_from<CRhinoObject> Object>
auto in_active_document(const Object& object) -> std::expected<std::reference_wrapper<const Object>, Refusal> {
    return object.DocumentRuntimeSerialNumber() == CRhinoDoc::ModelessUserInterfaceDocSerialNumber() ? std::expected<std::reference_wrapper<const Object>, Refusal>{object}
                                                                                                     : std::unexpected{Refusal::Unsupported};
}

// --- [CAGES]

auto build_cage(ON_NurbsCage& cage, const RasmRhinoCage& face) -> std::expected<void, Refusal> {
    const auto [order0, order1, order2] = std::to_array(face.structure.order);
    const auto [count0, count1, count2] = std::to_array(face.structure.cv_count);
    const auto corners = std::bit_cast<std::array<ON_3dPoint, std::extent_v<decltype(face.box_corners)>>>(face.box_corners);
    int cv_capacity{static_cast<int>(sizeof(ON_3dPoint) / sizeof(double))};
    if (ckd_mul(&cv_capacity, cv_capacity, count0) || ckd_mul(&cv_capacity, cv_capacity, count1) || ckd_mul(&cv_capacity, cv_capacity, count2)) {
        return std::unexpected{Refusal::Outside};
    }
    return cage.Create(corners.data(), order0, order1, order2, count0, count1, count2) && std::ranges::equal(cage.m_order, face.structure.order) ? std::expected<void, Refusal>{}
                                                                                                                                                 : std::unexpected{Refusal::Invalid};
}

template <std::predicate<CRhinoCageObject*> Place>
auto place_cage(const ON_3dmObjectAttributes& attributes, const RasmRhinoCage& face, Place place) -> std::expected<RasmRhinoUuid, Refusal> {
    auto cage = std::make_unique<ON_NurbsCage>();
    return build_cage(*cage, face).and_then([&attributes, &cage, &place] -> std::expected<RasmRhinoUuid, Refusal> {
        auto placed = std::make_unique<CRhinoCageObject>(attributes);
        return placed->SetCage(cage.release()) && std::invoke(place, placed.get()) ? std::expected<RasmRhinoUuid, Refusal>{std::bit_cast<RasmRhinoUuid>(placed.release()->ModelObjectId())}
                                                                                   : std::unexpected{Refusal::Declined};
    });
}

auto nurbs_form_of(const CRhinoCageObject& object) -> std::expected<NurbsForm, Refusal> {
    const ON_NurbsCage* const cage = object.Cage();
    if (cage == nullptr) {
        return std::unexpected{Refusal::Missing};
    }
    const auto [count0, count1, count2] = std::to_array(cage->m_cv_count);
    const auto cv_count = static_cast<std::size_t>(cage->CVCount());
    NurbsForm form{
        .structure = {.order = {cage->Order(0), cage->Order(1), cage->Order(2)}, .cv_count = {count0, count1, count2}},
        .points = ON_SimpleArray<ON_3dPoint>{cv_count},
        .weights = ON_SimpleArray<double>{cv_count},
        .knots = {},
    };
    for (const int index : std::views::indices(cage->CVCount())) {
        const auto [cv_index0, cv_index1, cv_index2] = std::array{index / count2 / count1, index / count2 % count1, index % count2};
        ON_3dPoint point{};
        if (!cage->GetCV(cv_index0, cv_index1, cv_index2, point)) {
            return std::unexpected{Refusal::Invalid};
        }
        form.points.Append(point);
        form.weights.Append(cage->Weight(cv_index0, cv_index1, cv_index2));
    }
    for (const auto [direction, knots] : std::views::zip(std::views::indices(static_cast<int>(std::ranges::size(cage->m_knot))), cage->m_knot)) {
        form.knots.Append(cage->KnotCount(direction), knots);
    }
    return form;
}

// --- [CONTROLS]

auto create_control(const RasmRhinoCage& face) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    auto control = std::make_unique<ON_MorphControl>();
    control->m_varient = cage_varient;
    return build_cage(control->m_nurbs_cage, face).and_then([&control] -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
        return ON_GetCageXform(control->m_nurbs_cage, control->m_nurbs_cage0) ? std::expected<std::unique_ptr<ON_Geometry>, Refusal>{std::move(control)} : std::unexpected{Refusal::Invalid};
    });
}

auto capture(const CRhinoMorphControl& control, const CRhinoObject& captive) -> std::expected<void, Refusal> {
    return control.IsReference() || captive.IsReference()                                                       ? std::unexpected{Refusal::Invalid}
           : RhinoCaptureObject(const_cast<CRhinoMorphControl*>(&control), const_cast<CRhinoObject*>(&captive)) ? std::expected<void, Refusal>{}
                                                                                                                : std::unexpected{Refusal::Declined};
}

auto turn_on_captive_grips(const CRhinoMorphControl& control, const CRhinoObject& captive) -> std::expected<void, Refusal> {
    return in_active_document(captive).and_then(
        [&control](const CRhinoObject& found) { return RhinoTurnOnCaptiveGrips(&control, &found) != nullptr ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Declined}; });
}

template <std::invocable<const CRhinoMorphControl&, const CRhinoObject&> Operation>
auto on_captive(const RasmRhinoObject& control, const RasmRhinoUuid& captive, Operation operation) -> std::expected<void, Refusal> {
    return derived_object_of<CRhinoMorphControl>(control).and_then([&control, &captive, &operation](const CRhinoMorphControl& found) {
        return object_of({.document = control.document, .id = captive}).and_then([&found, &operation](const CRhinoObject& held) { return operation(found, held); });
    });
}

auto control_of(const CRhinoObject& captive) -> std::expected<RasmRhinoUuid, Refusal> {
    const CRhinoMorphControl* const control = RhinoControlObject(&captive);
    return control == nullptr ? std::unexpected{Refusal::Missing} : std::expected<RasmRhinoUuid, Refusal>{std::bit_cast<RasmRhinoUuid>(control->ModelObjectId())};
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_document_cage_add(uint32_t document, RasmRhinoCage cage, RasmRhinoUuid* _Nonnull id) noexcept {
    return status_of(
        document_of(document).and_then([&cage](CRhinoDoc& found) { return place_cage(found.DefaultObjectAttributes(), cage, [&found](CRhinoCageObject* placed) { return found.AddObject(placed); }); }),
        *id);
}

extern "C" RasmRhinoStatus rasm_rhino_document_cage_replace(RasmRhinoObject object, RasmRhinoCage cage) noexcept {
    return status_of(derived_object_of<CRhinoCageObject>(object)
                         .and_then([&cage](const CRhinoCageObject& found) {
                             return place_cage(found.Attributes(), cage, [&found](CRhinoCageObject* placed) { return found.Document()->ReplaceObject(CRhinoObjRef{&found}, placed); });
                         })
                         .transform([](const RasmRhinoUuid&) {}));
}

extern "C" RasmRhinoStatus
rasm_rhino_document_cage_read(RasmRhinoObject object, RasmRhinoCageStructure* _Nonnull structure, void* _Nonnull points, void* _Nonnull weights, void* _Nonnull knots) noexcept {
    return status_of(derived_object_of<CRhinoCageObject>(object).and_then(nurbs_form_of).transform([structure, points, weights, knots](NurbsForm form) noexcept {
        *structure = form.structure;
        static_cast<ON_SimpleArray<ON_3dPoint>&>(*static_cast<ON_3dPointArray*>(points)) = std::move(form.points);
        *static_cast<ON_SimpleArray<double>*>(weights) = std::move(form.weights);
        *static_cast<ON_SimpleArray<double>*>(knots) = std::move(form.knots);
    }));
}

extern "C" RasmRhinoStatus rasm_rhino_document_cage_control_create(RasmRhinoCage cage, void* _Nullable* _Nonnull control) noexcept { return status_of(create_control(cage), *control); }

extern "C" RasmRhinoStatus rasm_rhino_document_cage_capture(RasmRhinoObject control, RasmRhinoUuid captive) noexcept { return status_of(on_captive(control, captive, capture)); }

extern "C" RasmRhinoStatus rasm_rhino_document_cage_captive_grips_turn_on(RasmRhinoObject control, RasmRhinoUuid captive) noexcept {
    return status_of(on_captive(control, captive, turn_on_captive_grips));
}

extern "C" RasmRhinoStatus rasm_rhino_document_cage_control_read(RasmRhinoObject captive, RasmRhinoUuid* _Nonnull control) noexcept {
    return status_of(object_of(captive).and_then(in_active_document<CRhinoObject>).and_then(control_of), *control);
}

extern "C" RasmRhinoStatus rasm_rhino_document_cage_captives_read(RasmRhinoObject control, void* _Nonnull captives) noexcept {
    return status_of(derived_object_of<CRhinoMorphControl>(control).and_then(in_active_document<CRhinoMorphControl>).transform([captives](const CRhinoMorphControl& found) {
        ON_SimpleArray<const CRhinoObject*> held;
        RhinoGetCaptiveObjects(&found, held);
        assign_range(*static_cast<ON_SimpleArray<ON_UUID>*>(captives), held, &CRhinoObject::ModelObjectId);
    }));
}

}
