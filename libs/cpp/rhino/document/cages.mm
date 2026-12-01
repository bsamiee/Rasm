#include <stdckdint.h>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/document/document.h"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::document {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr int cage_variant = 3;

constexpr auto corner_ends = std::to_array<std::array<int, 3>>({{0, 0, 0}, {1, 0, 0}, {1, 1, 0}, {0, 1, 0}, {0, 0, 1}, {1, 0, 1}, {1, 1, 1}, {0, 1, 1}});

static_assert(corner_ends.size() == std::extent_v<decltype(RasmRhinoCage::box_corners)>);

// --- [MODELS] --------------------------------------------------------------------------

struct CageForm {
    RasmRhinoCage definition;
    ON_SimpleArray<ON_3dPoint> points;
    ON_SimpleArray<double> weights;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CAGES]

auto build_cage(ON_NurbsCage& cage, const RasmRhinoCage& definition) -> std::expected<void, Refusal> {
    return points_of(definition.box_corners).and_then([&cage, &definition](const std::vector<ON_3dPoint>& corners) -> std::expected<void, Refusal> {
        const auto [order0, order1, order2] = std::to_array(definition.order);
        const auto [count0, count1, count2] = std::to_array(definition.cv_count);
        int cv_capacity{static_cast<int>(sizeof(ON_3dPoint) / sizeof(double))};
        if (ckd_mul(&cv_capacity, cv_capacity, count0) || ckd_mul(&cv_capacity, cv_capacity, count1) || ckd_mul(&cv_capacity, cv_capacity, count2)) {
            return std::unexpected{Refusal::OutOfRange};
        }
        return require(cage.Create(corners.data(), order0, order1, order2, count0, count1, count2) && std::ranges::equal(cage.m_order, definition.order), Refusal::Invalid);
    });
}

template <std::predicate<CRhinoCageObject*> Place>
auto place_cage(const ON_3dmObjectAttributes& attributes, const RasmRhinoCage& definition, Place place) -> std::expected<RasmRhinoUuid, Refusal> {
    auto cage = std::make_unique<ON_NurbsCage>();
    return build_cage(*cage, definition).and_then([&attributes, &cage, &place] -> std::expected<RasmRhinoUuid, Refusal> {
        auto placed = std::make_unique<CRhinoCageObject>(attributes);
        return placed->SetCage(cage.release()) && std::invoke(place, placed.get()) ? std::expected<RasmRhinoUuid, Refusal>{std::bit_cast<RasmRhinoUuid>(placed.release()->ModelObjectId())}
                                                                                   : std::unexpected{Refusal::Declined};
    });
}

auto set_cage(const RasmRhinoObject& target, const RasmRhinoCage& definition) -> std::expected<RasmRhinoUuid, Refusal> {
    return ON_UuidIsNil(std::bit_cast<ON_UUID>(target.id))
               ? document_of(target.document).and_then([&definition](CRhinoDoc& found) {
                     return place_cage(found.DefaultObjectAttributes(), definition, [&found](CRhinoCageObject* placed) { return found.AddObject(placed); });
                 })
               : object_of(target).and_then(cast<CRhinoCageObject>).and_then([&definition](const CRhinoCageObject& found) {
                     return place_cage(found.Attributes(), definition, [&found](CRhinoCageObject* placed) { return found.Document()->ReplaceObject(CRhinoObjRef{&found}, placed); });
                 });
}

auto nurbs_cage_of(const ON_Geometry& geometry) -> std::expected<std::reference_wrapper<const ON_NurbsCage>, Refusal> {
    const ON_MorphControl* const control = ON_MorphControl::Cast(&geometry);
    return control == nullptr                   ? cast<ON_NurbsCage>(geometry)
           : control->m_varient == cage_variant ? std::expected<std::reference_wrapper<const ON_NurbsCage>, Refusal>{control->m_nurbs_cage}
                                                : std::unexpected{Refusal::Mismatched};
}

auto points_at(const ON_NurbsCage& cage, std::span<const std::array<int, 3>> indices) -> std::expected<std::vector<ON_3dPoint>, Refusal> {
    return decode_each(indices, [&cage](const std::array<int, 3>& at) -> std::expected<ON_3dPoint, Refusal> {
        ON_3dPoint point{};
        return cage.GetCV(at[0], at[1], at[2], point) ? std::expected<ON_3dPoint, Refusal>{point} : std::unexpected{Refusal::Invalid};
    });
}

auto form_of(const ON_NurbsCage& cage) -> std::expected<CageForm, Refusal> {
    const auto [count0, count1, count2] = std::to_array(cage.m_cv_count);
    const auto grid = std::views::indices(cage.CVCount()) | std::views::transform([count1, count2](int index) { return std::array{index / count2 / count1, index / count2 % count1, index % count2}; })
                      | std::ranges::to<std::vector>();
    const auto corners =
        corner_ends | std::views::transform([count0, count1, count2](const std::array<int, 3>& ends) { return std::array{ends[0] * (count0 - 1), ends[1] * (count1 - 1), ends[2] * (count2 - 1)}; })
        | std::ranges::to<std::vector>();
    return build_from(
        [&cage, &grid, count0, count1, count2](const std::vector<ON_3dPoint>& points, const std::vector<ON_3dPoint>& box) {
            CageForm form{
                .definition = {.box_corners = {}, .order = {cage.Order(0), cage.Order(1), cage.Order(2)}, .cv_count = {count0, count1, count2}},
                .points = simple_array_of(points),
                .weights = simple_array_of(grid, [&cage](const std::array<int, 3>& at) { return cage.Weight(at[0], at[1], at[2]); }),
            };
            std::ranges::transform(box, std::span{form.definition.box_corners}.begin(), [](const ON_3dPoint& corner) { return std::bit_cast<RasmRhinoPoint>(corner); });
            return form;
        },
        points_at(cage, grid),
        points_at(cage, corners));
}

// --- [CONTROLS]

auto add_localizer(ON_MorphControl& control, const RasmRhinoLocalizer& localizer) -> std::expected<bool, Refusal> {
    const auto [kind, support, falloff, shape] = localizer;
    switch (kind) {
    case RasmRhinoLocalizerKindControl:
        return control.AddControlLocalizer(support, falloff);
    case RasmRhinoLocalizerKindSphere:
        return point_of(shape.center).transform([&control, support, falloff](const ON_3dPoint& center) { return control.AddSphereLocalizer(center, support, falloff); });
    case RasmRhinoLocalizerKindCylinder:
        return line_of(shape.axis).transform([&control, support, falloff](const ON_Line& axis) { return control.AddCylinderLocalizer(axis, support, falloff); });
    case RasmRhinoLocalizerKindBox:
        return control.AddBoxLocalizer(std::bit_cast<ON_BoundingBox>(shape.box), support, falloff);
    case RasmRhinoLocalizerKindPlane:
        return plane_of(shape.plane).transform([&control, support, falloff](const ON_Plane& plane) { return control.AddPlaneLocalizer(plane, support, falloff); });
    }
    return std::unexpected{Refusal::Invalid};
}

auto add_localizers(ON_MorphControl& control, std::span<const RasmRhinoLocalizer> localizers) -> std::expected<void, Refusal> {
    for (const RasmRhinoLocalizer& localizer : localizers) {
        if (const std::expected<void, Refusal> added = add_localizer(control, localizer).and_then(std::bind_back(require, Refusal::Invalid)); !added) {
            return added;
        }
    }
    return {};
}

auto create_morph_control(const RasmRhinoCage& definition, std::span<const RasmRhinoLocalizer> localizers) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    auto control = std::make_unique<ON_MorphControl>();
    control->m_varient = cage_variant;
    return build_cage(control->m_nurbs_cage, definition)
        .and_then([&control] { return require(ON_GetCageXform(control->m_nurbs_cage, control->m_nurbs_cage0), Refusal::Invalid); })
        .and_then([&control, localizers] { return add_localizers(*control, localizers); })
        .transform([&control] { return std::unique_ptr<ON_Geometry>{std::move(control)}; });
}

// --- [CAPTIVES]

auto in_active_document(const CRhinoObject& object) -> std::expected<std::reference_wrapper<const CRhinoObject>, Refusal> {
    return object.DocumentRuntimeSerialNumber() == CRhinoDoc::ModelessUserInterfaceDocSerialNumber() ? std::expected<std::reference_wrapper<const CRhinoObject>, Refusal>{object}
                                                                                                     : std::unexpected{Refusal::Unsupported};
}

auto control_object_of(const CRhinoObject& object) -> std::expected<std::reference_wrapper<const CRhinoMorphControl>, Refusal> {
    const CRhinoMorphControl* const control = CRhinoMorphControl::Cast(&object);
    return present(control == nullptr ? RhinoControlObject(&object) : control, Refusal::Declined);
}

auto capturable(const CRhinoObject& captive) -> std::expected<std::reference_wrapper<const CRhinoObject>, Refusal> {
    return captive.IsReference() || captive.GripsOn() != 0 ? std::unexpected{Refusal::Invalid} : std::expected<std::reference_wrapper<const CRhinoObject>, Refusal>{captive};
}

auto joining_objects(std::uint32_t document, const ON_SimpleArray<ON_UUID>& ids) -> std::expected<std::vector<std::reference_wrapper<const CRhinoObject>>, Refusal> {
    return elements_of(ids.Array(), ids.UnsignedCount()).and_then([document](std::span<const ON_UUID> joining) {
        return decode_each(joining, [document](const ON_UUID& id) { return object_of({.document = document, .id = std::bit_cast<RasmRhinoUuid>(id)}).and_then(capturable); });
    });
}

auto capture(const CRhinoMorphControl& control, std::span<const std::reference_wrapper<const CRhinoObject>> captives) -> std::expected<void, Refusal> {
    if (!captives.empty() && control.IsReference()) {
        return std::unexpected{Refusal::Invalid};
    }
    for (const CRhinoObject& captive : captives) {
        if (!RhinoCaptureObject(const_cast<CRhinoMorphControl*>(&control), const_cast<CRhinoObject*>(&captive)) || (control.GripsOn() != 0 && RhinoTurnOnCaptiveGrips(&control, &captive) == nullptr)) {
            return std::unexpected{Refusal::Declined};
        }
    }
    return {};
}

auto capture_joining(const RasmRhinoObject& target, const ON_SimpleArray<ON_UUID>& joining) -> std::expected<std::reference_wrapper<const CRhinoMorphControl>, Refusal> {
    return object_of(target).and_then(in_active_document).and_then(control_object_of).and_then([&target, &joining](const CRhinoMorphControl& control) {
        return joining_objects(target.document, joining)
            .and_then([&control](const std::vector<std::reference_wrapper<const CRhinoObject>>& captives) { return capture(control, captives); })
            .transform([&control] { return std::cref(control); });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_document_cage_set(RasmRhinoObject object, RasmRhinoCage cage, RasmRhinoUuid* _Nonnull id) noexcept { return status_of(set_cage(object, cage), *id); }

extern "C" RasmRhinoStatus rasm_rhino_document_cage_read(const void* _Nonnull geometry, RasmRhinoCage* _Nonnull cage, void* _Nonnull points, void* _Nonnull weights) noexcept {
    return status_of(nurbs_cage_of(*static_cast<const ON_Geometry*>(geometry)).and_then(form_of).transform([cage, points, weights](CageForm form) noexcept {
        *cage = form.definition;
        static_cast<ON_SimpleArray<ON_3dPoint>&>(*static_cast<ON_3dPointArray*>(points)) = std::move(form.points);
        *static_cast<ON_SimpleArray<double>*>(weights) = std::move(form.weights);
    }));
}

extern "C" RasmRhinoStatus rasm_rhino_document_morph_control_create(RasmRhinoCage cage, const RasmRhinoLocalizer* _Nullable localizers, size_t count, void* _Nullable* _Nonnull control) noexcept {
    return status_of(elements_of(localizers, count).and_then([&cage](std::span<const RasmRhinoLocalizer> rows) { return create_morph_control(cage, rows); }), *control);
}

extern "C" RasmRhinoStatus rasm_rhino_document_captives_capture(RasmRhinoObject object, const void* _Nonnull joining, void* _Nonnull captives, RasmRhinoUuid* _Nonnull control) noexcept {
    return status_of(capture_joining(object, *static_cast<const ON_SimpleArray<ON_UUID>*>(joining)).transform([captives](const CRhinoMorphControl& found) {
        ON_SimpleArray<const CRhinoObject*> captive_objects;
        RhinoGetCaptiveObjects(&found, captive_objects);
        assign_range(*static_cast<ON_SimpleArray<ON_UUID>*>(captives), captive_objects, &CRhinoObject::ModelObjectId);
        return std::bit_cast<RasmRhinoUuid>(found.ModelObjectId());
    }),
                     *control);
}

}
