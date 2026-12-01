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
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"

namespace rasm::rhino::document {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr int cage_varient = 3;
constexpr int cv_size = static_cast<int>(sizeof(ON_3dPoint) / sizeof(double));
constexpr int directions = static_cast<int>(std::extent_v<decltype(RasmRhinoCageStructure::order)>);

// --- [MODELS] --------------------------------------------------------------------------

struct NurbsForm {
    RasmRhinoCageStructure structure;
    ON_SimpleArray<ON_3dPoint> points;
    ON_SimpleArray<double> weights;
    ON_SimpleArray<double> knots;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CAGES]

auto build_cage(ON_NurbsCage& cage, const RasmRhinoCage& face) -> std::expected<void, Refusal> {
    const auto [order0, order1, order2] = std::to_array(face.structure.order);
    const auto [count0, count1, count2] = std::to_array(face.structure.cv_count);
    const auto corners = std::bit_cast<std::array<ON_3dPoint, std::extent_v<decltype(face.box_corners)>>>(face.box_corners);
    int cv_capacity{};
    if (ckd_mul(&cv_capacity, cv_size, count0) || ckd_mul(&cv_capacity, cv_capacity, count1) || ckd_mul(&cv_capacity, cv_capacity, count2)) {
        return std::unexpected{Refusal::Outside};
    }
    return cage.Create(corners.data(), order0, order1, order2, count0, count1, count2) && cage.IsValid() ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Invalid};
}

auto cage_of(const RasmRhinoCage& face) -> std::expected<std::unique_ptr<ON_NurbsCage>, Refusal> {
    auto cage = std::make_unique<ON_NurbsCage>();
    return build_cage(*cage, face).transform([&cage] { return std::move(cage); });
}

template <std::predicate<CRhinoCageObject*> Place>
auto place_cage(const ON_3dmObjectAttributes& attributes, const RasmRhinoCage& face, Place place) -> std::expected<RasmRhinoUuid, Refusal> {
    return cage_of(face).and_then([&attributes, &place](std::unique_ptr<ON_NurbsCage> cage) -> std::expected<RasmRhinoUuid, Refusal> {
        auto placed = std::make_unique<CRhinoCageObject>(attributes);
        if (!placed->SetCage(cage.release())) {
            return std::unexpected{Refusal::Invalid};
        }
        if (!std::invoke(place, placed.get())) {
            return std::unexpected{Refusal::Declined};
        }
        return std::bit_cast<RasmRhinoUuid>(placed.release()->ModelObjectId());
    });
}

auto cage_object_of(const RasmRhinoObject& object) -> std::expected<std::reference_wrapper<const CRhinoCageObject>, Refusal> {
    return object_of(object).and_then([](const CRhinoObject& found) { return cast<CRhinoCageObject>(found); });
}

auto add_cage(CRhinoDoc& document, const RasmRhinoCage& face) -> std::expected<RasmRhinoUuid, Refusal> {
    return place_cage(document.DefaultObjectAttributes(), face, [&document](CRhinoCageObject* placed) { return document.AddObject(placed); });
}

auto replace_cage(CRhinoDoc& document, const RasmRhinoObject& object, const RasmRhinoCage& face) -> std::expected<RasmRhinoUuid, Refusal> {
    return cage_object_of(object).and_then([&document, &face](const CRhinoCageObject& found) {
        return place_cage(found.Attributes(), face, [&document, &found](CRhinoCageObject* placed) { return document.ReplaceObject(CRhinoObjRef{&found}, placed); });
    });
}

auto nurbs_cage_of(const CRhinoCageObject& object) -> std::expected<std::reference_wrapper<const ON_NurbsCage>, Refusal> {
    const ON_NurbsCage* const cage = object.Cage();
    return cage == nullptr ? std::unexpected{Refusal::Missing} : std::expected<std::reference_wrapper<const ON_NurbsCage>, Refusal>{*cage};
}

auto grid_of(const ON_NurbsCage& cage [[clang::lifetimebound]]) {
    return std::views::indices(cage.CVCount(0)) | std::views::transform([&cage](int cv_index0) {
               return std::views::indices(cage.CVCount(1)) | std::views::transform([&cage, cv_index0](int cv_index1) {
                          return std::views::indices(cage.CVCount(2)) | std::views::transform([cv_index0, cv_index1](int cv_index2) { return std::array{cv_index0, cv_index1, cv_index2}; });
                      })
                      | std::views::join;
           })
           | std::views::join;
}

auto knots_of(const ON_NurbsCage& cage) -> ON_SimpleArray<double> {
    const auto counts = std::views::indices(directions) | std::views::transform([&cage](int direction) { return cage.KnotCount(direction); });
    ON_SimpleArray<double> knots{static_cast<std::size_t>(std::ranges::fold_left(counts, 0, std::plus{}))};
    for (const int direction : std::views::indices(directions)) {
        for (const int index : std::views::indices(cage.KnotCount(direction))) {
            knots.Append(cage.Knot(direction, index));
        }
    }
    return knots;
}

auto nurbs_form_of(const ON_NurbsCage& cage) -> std::expected<NurbsForm, Refusal> {
    NurbsForm form{
        .structure = {.order = {cage.Order(0), cage.Order(1), cage.Order(2)}, .cv_count = {cage.CVCount(0), cage.CVCount(1), cage.CVCount(2)}},
        .points = ON_SimpleArray<ON_3dPoint>{static_cast<std::size_t>(cage.CVCount())},
        .weights = ON_SimpleArray<double>{static_cast<std::size_t>(cage.CVCount())},
        .knots = knots_of(cage),
    };
    for (const auto [cv_index0, cv_index1, cv_index2] : grid_of(cage)) {
        ON_3dPoint point{};
        if (!cage.GetCV(cv_index0, cv_index1, cv_index2, point)) {
            return std::unexpected{Refusal::Invalid};
        }
        form.points.Append(point);
        form.weights.Append(cage.Weight(cv_index0, cv_index1, cv_index2));
    }
    return form;
}

// --- [CONTROLS]

auto in_active_document(const CRhinoObject& object) -> bool { return object.Document() == RhinoApp().ActiveDoc(); }

auto morph_control_of(const RasmRhinoObject& control) -> std::expected<std::reference_wrapper<const CRhinoMorphControl>, Refusal> {
    return object_of(control).and_then([](const CRhinoObject& found) { return cast<CRhinoMorphControl>(found); });
}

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
    return !in_active_document(captive)                             ? std::unexpected{Refusal::Unsupported}
           : RhinoTurnOnCaptiveGrips(&control, &captive) != nullptr ? std::expected<void, Refusal>{}
                                                                    : std::unexpected{Refusal::Declined};
}

template <std::invocable<const CRhinoMorphControl&, const CRhinoObject&> Operation>
auto on_captive(const RasmRhinoObject& control, const RasmRhinoUuid& captive, Operation operation) -> std::expected<void, Refusal> {
    return morph_control_of(control).and_then([&control, &captive, &operation](const CRhinoMorphControl& found) {
        return object_of({.document = control.document, .id = captive}).and_then([&found, &operation](const CRhinoObject& held) { return operation(found, held); });
    });
}

auto control_of(const CRhinoObject& captive) -> std::expected<RasmRhinoUuid, Refusal> {
    if (!in_active_document(captive)) {
        return std::unexpected{Refusal::Unsupported};
    }
    const CRhinoMorphControl* const control = RhinoControlObject(&captive);
    return control == nullptr ? std::unexpected{Refusal::Missing} : std::expected<RasmRhinoUuid, Refusal>{std::bit_cast<RasmRhinoUuid>(control->ModelObjectId())};
}

auto captives_of(const CRhinoMorphControl& control) -> std::expected<ON_SimpleArray<const CRhinoObject*>, Refusal> {
    if (!in_active_document(control)) {
        return std::unexpected{Refusal::Unsupported};
    }
    ON_SimpleArray<const CRhinoObject*> found;
    RhinoGetCaptiveObjects(&control, found);
    return found;
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_document_cage_add(uint32_t document, RasmRhinoCage cage, RasmRhinoUuid* _Nonnull id) noexcept {
    return status_of(document_of(document).and_then([&cage](CRhinoDoc& found) { return add_cage(found, cage); }), *id);
}

extern "C" RasmRhinoStatus rasm_rhino_document_cage_replace(RasmRhinoObject object, RasmRhinoCage cage, RasmRhinoUuid* _Nonnull id) noexcept {
    return status_of(document_of(object.document).and_then([&object, &cage](CRhinoDoc& found) { return replace_cage(found, object, cage); }), *id);
}

extern "C" RasmRhinoStatus
rasm_rhino_document_cage_read(RasmRhinoObject object, RasmRhinoCageStructure* _Nonnull structure, void* _Nonnull points, void* _Nonnull weights, void* _Nonnull knots) noexcept {
    return status_of(cage_object_of(object).and_then(nurbs_cage_of).and_then(nurbs_form_of).transform([structure, points, weights, knots](NurbsForm form) noexcept {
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
    return status_of(object_of(captive).and_then(control_of), *control);
}

extern "C" RasmRhinoStatus rasm_rhino_document_cage_captives_read(RasmRhinoObject control, void* _Nonnull captives) noexcept {
    return status_of(morph_control_of(control).and_then(captives_of).transform([captives](const ON_SimpleArray<const CRhinoObject*>& found) {
        assign_range(*static_cast<ON_SimpleArray<ON_UUID>*>(captives), found, [](const CRhinoObject* captive) { return captive->ModelObjectId(); });
    }));
}

}
