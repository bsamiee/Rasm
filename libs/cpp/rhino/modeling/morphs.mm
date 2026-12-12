#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "rhino/modeling/morphs.h"

#include <stdckdint.h>

#include <algorithm>
#include <array>
#include <bit>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"

namespace rasm::rhino::modeling {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Configured final : ON_SpaceMorph {
    std::reference_wrapper<const ON_SpaceMorph> source;

    Configured(const ON_SpaceMorph& morph [[clang::lifetimebound]], rasm_rhino_morph_settings settings)
        : source{morph} {
        SetTolerance(settings.tolerance);
        SetPreserveStructure(settings.preserve_structure);
        SetQuickPreview(settings.quick_preview);
    }

    auto MorphPoint(ON_3dPoint point) const -> ON_3dPoint override { return source.get().MorphPoint(point); }

    auto Morph4dPoint(ON_4dPoint point) const -> ON_4dPoint override { return source.get().Morph4dPoint(point); }

    auto MorphVector(ON_3dPoint tail, ON_3dVector vector) const -> ON_3dVector override { return source.get().MorphVector(tail, vector); }

    auto Ev1Der(ON_3dPoint at, ON_3dPoint& point, ON_3dVector& dr, ON_3dVector& ds, ON_3dVector& dt) const -> bool override { return source.get().Ev1Der(at, point, dr, ds, dt); }

    auto IsIdentity(const ON_BoundingBox& box) const -> bool override { return source.get().IsIdentity(box); }
};

struct Control_morph final : ON_CageMorph {
    ON_MorphControl control;

    explicit Control_morph(const ON_MorphControl& source)
        : control{source} {}
};

struct Sequence_morph final : ON_SpaceMorph {
    std::vector<std::reference_wrapper<const ON_SpaceMorph>> morphs;

    explicit Sequence_morph(std::vector<std::reference_wrapper<const ON_SpaceMorph>> parts)
        : morphs{std::move(parts)} {}

    auto MorphPoint(ON_3dPoint point) const -> ON_3dPoint override {
        return std::ranges::fold_left(morphs, point, [](ON_3dPoint current, const ON_SpaceMorph& morph) { return morph.MorphPoint(current); });
    }

    auto IsIdentity(const ON_BoundingBox& box) const -> bool override {
        return std::ranges::all_of(morphs, [&](const ON_SpaceMorph& morph) { return morph.IsIdentity(box); });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto bend(const rasm_rhino_morph_bend& args) -> std::expected<std::unique_ptr<ON_SpaceMorph>, Refusal> {
    return build_from(
        [&](ON_Line spine, ON_3dPoint through) {
            auto morph = std::make_unique<CRhinoBendSpaceMorph>();
            morph->m_bStraightEnd = args.straight;
            morph->m_bSymmetric = args.symmetric;
            morph->SetNonAttenuated(args.non_attenuated);
            return require(morph->SetSpine(spine) && morph->SetArc(through, args.angle_degrees) && morph->IsValid(), Refusal::invalid).transform([&] {
                return std::unique_ptr<ON_SpaceMorph>{std::move(morph)};
            });
        },
        line_of(args.spine),
        point_of(args.through));
}

auto flow(const rasm_rhino_morph_flow& args) -> std::expected<std::unique_ptr<ON_SpaceMorph>, Refusal> {
    const auto surface = decode_optional(borrowed(static_cast<const ON_Geometry*>(args.surface)), cast<ON_Surface>);
    return build_from(
        [&](const ON_Curve& from, const ON_Curve& to, std::optional<std::reference_wrapper<const ON_Surface>> on) {
            auto morph = std::make_unique<CRhinoFlowSpaceMorph>();
            morph->FlowInit(&from, args.reverse_origin, &to, args.reverse_target, args.prevent_stretching, on ? &on->get() : nullptr);
            morph->m_bStairlike = args.stairlike;
            const auto radii = std::bit_cast<ON_Interval>(args.radii);
            return require(
                morph->m_fastflow_crv_from && morph->m_fastflow_crv_to && (!on || morph->m_fastflow_srf_to)
                    && (radii == ON_Interval(ON_UNSET_VALUE, ON_UNSET_VALUE) || (radii.IsValid() && radii.IsIncreasing() && ON_IsValidPositiveNumber(radii[0]) && morph->SetRadii(radii[0], radii[1]))),
                Refusal::invalid)
                .transform([&] { return std::unique_ptr<ON_SpaceMorph>{std::move(morph)}; });
        },
        geometry_of<ON_Curve>(args.origin),
        geometry_of<ON_Curve>(args.target),
        surface);
}

auto lattice(const rasm_rhino_morph_lattice& args) -> std::expected<std::unique_ptr<ON_SpaceMorph>, Refusal> {
    const auto [count_u, count_v, count_w] = std::to_array(args.cv_count);
    int value_count{};
    const auto transform = std::bit_cast<ON_Xform>(args.world_to_unit);
    return require(count_u >= 2 && count_v >= 2 && count_w >= 2 && transform.IsAffine(), Refusal::invalid)
        .and_then([&] {
            return require(!ckd_mul(&value_count, count_u, count_v) && !ckd_mul(&value_count, value_count, count_w) && value_count <= std::numeric_limits<int>::max() / 3, Refusal::out_of_range);
        })
        .and_then([&] { return require(std::cmp_equal(value_count, args.count), Refusal::mismatched); })
        .and_then([&] { return elements_of(args.points, args.count); })
        .and_then(points_of)
        .and_then([&](const std::vector<ON_3dPoint>& points) {
            auto morph = std::make_unique<ON_BezierCageMorph>();
            ON_BezierCage cage;
            return require(cage.Create(3, false, count_u, count_v, count_w), Refusal::out_of_memory)
                .and_then([&] {
                    return require(std::ranges::all_of(std::views::indices(value_count),
                                       [&](int index) { return cage.SetCV(index % count_u, (index / count_u) % count_v, index / count_u / count_v, points[static_cast<std::size_t>(index)]); }),
                        Refusal::invalid);
                })
                .and_then([&] { return require(morph->SetBezierCage(cage) && morph->SetXform(transform), Refusal::invalid); })
                .transform([&] { return std::unique_ptr<ON_SpaceMorph>{std::move(morph)}; });
        });
}

auto make(const rasm_rhino_morph_definition& definition) -> std::expected<std::unique_ptr<ON_SpaceMorph>, Refusal> {
    switch (definition.kind) {
    case rasm_rhino_morph_kind_bend:
        return bend(definition.source.bend);
    case rasm_rhino_morph_kind_flow:
        return flow(definition.source.flow);
    case rasm_rhino_morph_kind_control:
        return geometry_of<ON_MorphControl>(definition.source.control).and_then([](const ON_MorphControl& control) {
            auto morph = std::make_unique<Control_morph>(control);
            return require(morph->control.GetCageMorph(*morph), Refusal::invalid).transform([&] { return std::unique_ptr<ON_SpaceMorph>{std::move(morph)}; });
        });
    case rasm_rhino_morph_kind_lattice:
        return lattice(definition.source.lattice);
    case rasm_rhino_morph_kind_sequence:
        return elements_of(definition.source.sequence.morphs, definition.source.sequence.count)
            .and_then([](std::span<const void* const> parts) { return decode_each(parts, [](const void* raw) { return present(static_cast<const ON_SpaceMorph*>(raw), Refusal::invalid); }); })
            .transform([](std::vector<std::reference_wrapper<const ON_SpaceMorph>> parts) -> std::unique_ptr<ON_SpaceMorph> { return std::make_unique<Sequence_morph>(std::move(parts)); });
    }
    return std::unexpected{Refusal::invalid};
}

auto morph_object(const CRhinoObject& subject, const ON_SpaceMorph& source, rasm_rhino_object_morph options) -> std::expected<rasm_rhino_uuid, Refusal> {
    return build_from(
        [&](CRhinoDoc& doc, rasm_rhino_object_morph_mode mode) {
            const auto* const brep = ON_Brep::Cast(subject.Geometry());
            auto settings = options.settings;
            settings.preserve_structure = settings.preserve_structure && ON_Extrusion::Cast(subject.Geometry()) == nullptr && (brep == nullptr || brep->m_F.Count() == 1);
            const Configured morph{source, settings};
            const bool rigid = mode == rasm_rhino_object_morph_mode_rigid || CRhinoInstanceObject::Cast(&subject) != nullptr;
            const auto place = [&] {
                ON_Plane frame;
                return subject.GetFrame(frame) ? frame : ON_Plane{subject.BoundingBox().Center(), ON_3dVector::ZAxis};
            };
            const auto transformed = [&] -> std::expected<std::reference_wrapper<CRhinoObject>, Refusal> {
                const auto rest = place();
                auto moved = rest;
                return require(moved.Morph(morph), Refusal::declined).and_then([&] {
                    return present(doc.TransformObject(&subject, ON_Xform::RotationTransformation(rest, moved), true, options.replace, false, false), Refusal::declined);
                });
            };
            return (rigid ? transformed() : present(doc.MorphObject(&subject, morph, true, options.replace), Refusal::declined)).transform([](const CRhinoObject& changed) {
                return std::bit_cast<rasm_rhino_uuid>(changed.ModelObjectId());
            });
        },
        document_of(subject.DocumentRuntimeSerialNumber()),
        enumerator_of(options.mode));
}

auto morph_geometry(const ON_SpaceMorph& source, rasm_rhino_morph_settings settings, std::span<void* const> objects, std::size_t& refused) -> std::expected<void, Refusal> {
    const auto index_of = [&](auto found) { return static_cast<std::size_t>(std::ranges::distance(objects.begin(), found)); };
    const auto missing = std::ranges::find(objects, nullptr);
    refused = index_of(missing);
    return require(ON_IsValid(settings.tolerance) && missing == objects.end(), Refusal::invalid).and_then([&] {
        const Configured configured{source, settings};
        const auto unmorphed = std::ranges::find_if_not(objects, [&](void* raw) { return static_cast<ON_Geometry*>(raw)->Morph(configured); });
        refused = index_of(unmorphed);
        return require(unmorphed == objects.end(), Refusal::declined);
    });
}

auto morph_points(const ON_SpaceMorph& morph, std::span<const rasm_rhino_point> input, std::span<rasm_rhino_point> output) -> std::expected<void, Refusal> {
    return points_of(input).and_then([&](std::vector<ON_3dPoint> points) {
        std::ranges::transform(points, points.begin(), [&](ON_3dPoint point) { return morph.MorphPoint(point); });
        return require(std::ranges::all_of(points, &ON_3dPoint::IsValid), Refusal::invalid).transform([&] {
            std::ranges::transform(points, output.begin(), std::bit_cast<rasm_rhino_point, ON_3dPoint>);
        });
    });
}

auto morph_plane(const ON_SpaceMorph& morph, const rasm_rhino_plane& plane) -> std::expected<rasm_rhino_plane, Refusal> {
    return plane_of(plane).and_then([&](ON_Plane value) {
        return require(value.Morph(morph) && value.IsValid(), Refusal::declined).transform([&] {
            const auto& equation = value.plane_equation;
            return rasm_rhino_plane{
                .origin = std::bit_cast<rasm_rhino_point>(value.origin),
                .xaxis = std::bit_cast<rasm_rhino_vector>(value.xaxis),
                .yaxis = std::bit_cast<rasm_rhino_vector>(value.yaxis),
                .zaxis = std::bit_cast<rasm_rhino_vector>(value.zaxis),
                .equation = {equation.x, equation.y, equation.z, equation.d},
            };
        });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_morph_create(const rasm_rhino_morph_definition* definition, void* _Nullable* _Nonnull morph) noexcept {
    return boundary(borrowed(morph), make, borrowed(definition));
}

extern "C" void rasm_rhino_morph_destroy(void* _Nullable morph) noexcept { const std::unique_ptr<ON_SpaceMorph> destroyed{static_cast<ON_SpaceMorph*>(morph)}; }

extern "C" rasm_rhino_status rasm_rhino_morph_apply(const void* morph, rasm_rhino_morph_settings settings, void* _Nullable const* _Nullable geometries, size_t count, size_t* refused) noexcept {
    return boundary(
        [=](const ON_SpaceMorph& source, size_t& index) {
            index = count;
            return elements_of(geometries, count).and_then([&](std::span<void* const> objects) { return morph_geometry(source, settings, objects, index); });
        },
        borrowed(static_cast<const ON_SpaceMorph*>(morph)),
        borrowed(refused));
}

extern "C" rasm_rhino_status rasm_rhino_points_morph(const void* morph, const rasm_rhino_point* _Nullable points, size_t count, rasm_rhino_point* _Nullable morphed) noexcept {
    return boundary(
        [=](const ON_SpaceMorph& source) {
            return build_from([&](std::span<const rasm_rhino_point> input, std::span<rasm_rhino_point> output) { return morph_points(source, input, output); },
                elements_of(points, count),
                elements_of(morphed, count));
        },
        borrowed(static_cast<const ON_SpaceMorph*>(morph)));
}

extern "C" rasm_rhino_status rasm_rhino_planes_morph(
    const void* morph, rasm_rhino_morph_settings settings, const rasm_rhino_plane* _Nullable planes, size_t count, rasm_rhino_plane* _Nullable morphed) noexcept {
    return boundary(
        [=](const ON_SpaceMorph& source) {
            return build_from(
                [&](double, std::span<const rasm_rhino_plane> input, std::span<rasm_rhino_plane> output) {
                    const Configured configured{source, settings};
                    return decode_each(input, [&](const rasm_rhino_plane& plane) { return morph_plane(configured, plane); }).transform([&](const std::vector<rasm_rhino_plane>& values) {
                        std::ranges::copy(values, output.begin());
                    });
                },
                valid(settings.tolerance),
                elements_of(planes, count),
                elements_of(morphed, count));
        },
        borrowed(static_cast<const ON_SpaceMorph*>(morph)));
}

extern "C" rasm_rhino_status rasm_rhino_objects_morph(rasm_rhino_object object, const void* morph, rasm_rhino_object_morph options, rasm_rhino_uuid* id) noexcept {
    return boundary(
        borrowed(id),
        [=](const ON_SpaceMorph& source) {
            return object_of(object).and_then(
                [&](const CRhinoObject& found) { return require(ON_IsValid(options.settings.tolerance), Refusal::invalid).and_then([&] { return morph_object(found, source, options); }); });
        },
        borrowed(static_cast<const ON_SpaceMorph*>(morph)));
}

}
