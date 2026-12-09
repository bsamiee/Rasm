#include "rhino/cages/cages.h"

#include <stdckdint.h>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <expected>
#include <functional>
#include <mdspan>
#include <memory>
#include <ranges>
#include <span>
#include <utility>

#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::cages {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr int cage_variant = 3;

constexpr auto corner_ends = std::to_array<std::array<std::size_t, 3>>({{0, 0, 0}, {1, 0, 0}, {1, 1, 0}, {0, 1, 0}, {0, 0, 1}, {1, 0, 1}, {1, 1, 1}, {0, 1, 1}});

static_assert(corner_ends.size() == std::extent_v<decltype(rasm_rhino_cage::box_corners)>);

// --- [OPERATIONS] ----------------------------------------------------------------------

auto build_cage(ON_NurbsCage& cage, const rasm_rhino_cage& definition) -> std::expected<void, Refusal> {
    const auto [order0, order1, order2] = std::to_array(definition.order);
    const auto [count0, count1, count2] = std::to_array(definition.cv_count);
    int cv_capacity{static_cast<int>(sizeof(ON_3dPoint) / sizeof(double))};
    if (ckd_mul(&cv_capacity, cv_capacity, count0) || ckd_mul(&cv_capacity, cv_capacity, count1) || ckd_mul(&cv_capacity, cv_capacity, count2)) {
        return std::unexpected{Refusal::out_of_range};
    }
    return require(cage.Create(std::bit_cast<std::array<ON_3dPoint, corner_ends.size()>>(definition.box_corners).data(), order0, order1, order2, count0, count1, count2)
                       && std::ranges::equal(cage.m_order, definition.order),
                   Refusal::invalid);
}

template <std::predicate<CRhinoCageObject*> Place>
auto place_cage(const ON_3dmObjectAttributes& attributes, const rasm_rhino_cage& definition, Place place) -> std::expected<rasm_rhino_uuid, Refusal> {
    auto cage = std::make_unique<ON_NurbsCage>();
    return build_cage(*cage, definition).and_then([&attributes, &cage, &place] -> std::expected<rasm_rhino_uuid, Refusal> {
        auto placed = std::make_unique<CRhinoCageObject>(attributes);
        placed->SetCage(cage.release());
        return place(placed.get()) ? std::expected<rasm_rhino_uuid, Refusal>{std::bit_cast<rasm_rhino_uuid>(placed.release()->ModelObjectId())} : std::unexpected{Refusal::declined};
    });
}

auto add_localizer(ON_MorphControl& control, const rasm_rhino_localizer& localizer) -> bool {
    const auto& [kind, support, falloff, shape] = localizer;
    switch (kind) {
    case rasm_rhino_localizer_kind_control:
        return control.AddControlLocalizer(support, falloff);
    case rasm_rhino_localizer_kind_sphere:
        return control.AddSphereLocalizer(std::bit_cast<ON_3dPoint>(shape.center), support, falloff);
    case rasm_rhino_localizer_kind_cylinder:
        return control.AddCylinderLocalizer(ON_Line{std::bit_cast<ON_3dPoint>(shape.axis.from), std::bit_cast<ON_3dPoint>(shape.axis.to)}, support, falloff);
    case rasm_rhino_localizer_kind_box:
        return control.AddBoxLocalizer(std::bit_cast<ON_BoundingBox>(shape.box), support, falloff);
    case rasm_rhino_localizer_kind_plane:
        return control.AddPlaneLocalizer(ON_Plane{std::bit_cast<ON_3dPoint>(shape.plane.origin), std::bit_cast<ON_3dVector>(shape.plane.zaxis)}, support, falloff);
    }
    return false;
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_cages_cage_set(rasm_rhino_object object, rasm_rhino_cage cage, rasm_rhino_uuid* id) noexcept {
    return status_of(ON_UuidIsNil(std::bit_cast<ON_UUID>(object.id))
                         ? document_of(object.document).and_then([&cage](CRhinoDoc& found) {
                               return place_cage(found.DefaultObjectAttributes(), cage, [&found](CRhinoCageObject* placed) { return found.AddObject(placed); });
                           })
                         : object_of(object).and_then(cast<CRhinoCageObject>).and_then([&cage](const CRhinoCageObject& found) {
                               return place_cage(found.Attributes(), cage, [&found](CRhinoCageObject* placed) { return found.Document()->ReplaceObject(CRhinoObjRef{&found}, placed); });
                           }),
                     *id);
}

extern "C" rasm_rhino_status rasm_rhino_cages_cage_read(const void* geometry, rasm_rhino_cage* cage, void* points, void* weights) noexcept {
    return status_of(geometry_of<ON_Geometry>(geometry)
                         .and_then([](const ON_Geometry& lent) -> std::expected<std::reference_wrapper<const ON_NurbsCage>, Refusal> {
                             const ON_MorphControl* const morph_control = ON_MorphControl::Cast(&lent);
                             return morph_control == nullptr                   ? cast<ON_NurbsCage>(lent)
                                    : morph_control->m_varient == cage_variant ? std::expected<std::reference_wrapper<const ON_NurbsCage>, Refusal>{morph_control->m_nurbs_cage}
                                                                               : std::unexpected{Refusal::mismatched};
                         })
                         .and_then([points, weights](const ON_NurbsCage& found) -> std::expected<rasm_rhino_cage, Refusal> {
                             if (!found.IsValid()) {
                                 return std::unexpected{Refusal::invalid};
                             }
                             const auto [count0, count1, count2] = std::to_array(found.m_cv_count);
                             ON_SimpleArray<ON_3dPoint> cv_points{static_cast<std::size_t>(found.CVCount())};
                             ON_SimpleArray<double> cv_weights{static_cast<std::size_t>(found.CVCount())};
                             for (const int index : std::views::indices(found.CVCount())) {
                                 const std::array at{index / count2 / count1, index / count2 % count1, index % count2};
                                 if (!found.GetCV(at[0], at[1], at[2], cv_points.AppendNew())) {
                                     return std::unexpected{Refusal::invalid};
                                 }
                                 cv_weights.Append(found.Weight(at[0], at[1], at[2]));
                             }
                             const std::mdspan grid{cv_points.Array(), count0, count1, count2};
                             rasm_rhino_cage definition{.box_corners = {}, .order = {found.Order(0), found.Order(1), found.Order(2)}, .cv_count = {count0, count1, count2}};
                             std::ranges::transform(corner_ends, std::span{definition.box_corners}.begin(), [&grid](const std::array<std::size_t, 3>& ends) {
                                 return std::bit_cast<rasm_rhino_point>(grid[ends[0] * (grid.extent(0) - 1), ends[1] * (grid.extent(1) - 1), ends[2] * (grid.extent(2) - 1)]);
                             });
                             static_cast<ON_SimpleArray<ON_3dPoint>&>(*static_cast<ON_3dPointArray*>(points)) = std::move(cv_points);
                             *static_cast<ON_SimpleArray<double>*>(weights) = std::move(cv_weights);
                             return definition;
                         }),
                     *cage);
}

extern "C" rasm_rhino_status rasm_rhino_cages_morph_control_create(rasm_rhino_cage cage, const rasm_rhino_localizer* _Nullable localizers, size_t count, void* _Nullable* _Nonnull control) noexcept {
    return status_of(elements_of(localizers, count).and_then([&cage](std::span<const rasm_rhino_localizer> rows) {
        auto morph_control = std::make_unique<ON_MorphControl>();
        morph_control->m_varient = cage_variant;
        return build_cage(morph_control->m_nurbs_cage, cage)
            .and_then([&morph_control, rows] {
                ON_GetCageXform(morph_control->m_nurbs_cage, morph_control->m_nurbs_cage0);
                return require(std::ranges::all_of(rows, std::bind_front(add_localizer, std::ref(*morph_control))), Refusal::invalid);
            })
            .transform([&morph_control] { return std::unique_ptr<ON_Geometry>{std::move(morph_control)}; });
    }),
                     *control);
}

extern "C" rasm_rhino_status rasm_rhino_cages_captives_capture(rasm_rhino_object object, const void* joining, void* captives, rasm_rhino_uuid* control) noexcept {
    const auto& joining_ids = *static_cast<const ON_SimpleArray<ON_UUID>*>(joining);
    return status_of(build_from(
                         [captives](const CRhinoMorphControl& found, std::span<const std::reference_wrapper<const CRhinoObject>> joining_objects) -> std::expected<rasm_rhino_uuid, Refusal> {
                             if (!joining_objects.empty() && found.IsReference()) {
                                 return std::unexpected{Refusal::invalid};
                             }
                             for (const CRhinoObject& captive : joining_objects) {
                                 if (!RhinoCaptureObject(const_cast<CRhinoMorphControl*>(&found), const_cast<CRhinoObject*>(&captive))
                                     || (found.GripsOn() != 0 && RhinoTurnOnCaptiveGrips(&found, &captive) == nullptr)) {
                                     return std::unexpected{Refusal::declined};
                                 }
                             }
                             ON_SimpleArray<const CRhinoObject*> captive_objects;
                             RhinoGetCaptiveObjects(&found, captive_objects);
                             assign_range(*static_cast<ON_SimpleArray<ON_UUID>*>(captives), captive_objects, &CRhinoObject::ModelObjectId);
                             return std::bit_cast<rasm_rhino_uuid>(found.ModelObjectId());
                         },
                         object_of(object).and_then([](const CRhinoObject& found) {
                             return require(found.DocumentRuntimeSerialNumber() == CRhinoDoc::ModelessUserInterfaceDocSerialNumber(), Refusal::unsupported).and_then([&found] {
                                 const CRhinoMorphControl* const morph_control = CRhinoMorphControl::Cast(&found);
                                 return present(morph_control == nullptr ? RhinoControlObject(&found) : morph_control, Refusal::declined);
                             });
                         }),
                         elements_of(joining_ids.Array(), joining_ids.UnsignedCount()).and_then([&object](std::span<const ON_UUID> ids) {
                             return decode_each(ids, [&object](const ON_UUID& id) {
                                 return object_of({.document = object.document, .id = std::bit_cast<rasm_rhino_uuid>(id)}).and_then([](const CRhinoObject& captive) {
                                     return captive.IsReference() || captive.GripsOn() != 0 ? std::unexpected{Refusal::invalid}
                                                                                            : std::expected<std::reference_wrapper<const CRhinoObject>, Refusal>{captive};
                                 });
                             });
                         })),
                     *control);
}

}
