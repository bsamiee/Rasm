#include "rhino/modeling/morphs.h"

#include <dispatch/dispatch.h>
#include <magic_enum/magic_enum.hpp>
#include <simd/simd.h>
#include <stdckdint.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <expected>
#include <functional>
#include <memory>
#include <memory_resource>
#include <numeric>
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

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t lanes = sizeof(simd_double8) / sizeof(double);
constexpr std::size_t run_length = 128 * lanes;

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

struct Batched_morph : ON_SpaceMorph {
    virtual auto morph_all(std::span<ON_3dPoint> points) const -> void = 0;
};

struct Lattice_morph final : Batched_morph {
    std::array<std::array<double, 4>, 4> world_to_unit;
    std::array<int, 3> counts;
    std::vector<ON_3dPoint> weighted;

    Lattice_morph(const ON_Xform& transform, std::array<int, 3> cv_counts, std::span<const rasm_rhino_point> points)
        : world_to_unit{std::bit_cast<std::array<std::array<double, 4>, 4>>(transform)},
          counts{cv_counts},
          weighted{std::from_range, std::views::indices(points.size()) | std::views::transform([&](std::size_t index) {
                       const auto across = static_cast<std::size_t>(cv_counts[0]);
                       const auto along = static_cast<std::size_t>(cv_counts[1]);
                       const auto binomial = [&](std::size_t axis, std::size_t step) {
                           const auto at = static_cast<int>(step);
                           return ON_BinomialCoefficient(at, cv_counts[axis] - 1 - at);
                       };
                       return binomial(0, index % across) * binomial(1, (index / across) % along) * binomial(2, index / across / along) * std::bit_cast<ON_3dPoint>(points[index]);
                   })} {}

    auto MorphPoint(ON_3dPoint point) const -> ON_3dPoint override { return std::bit_cast<ON_3dPoint>(place(std::array{point.x, point.y, point.z})); }

    auto morph_all(std::span<ON_3dPoint> points) const -> void override {
        dispatch_apply((points.size() + run_length - 1) / run_length, DISPATCH_APPLY_AUTO, ^(std::size_t run) {
            const auto held = points.subspan(run * run_length);
            morph_run(held.first(std::min(held.size(), run_length)));
        });
    }

private:
    auto morph_run(std::span<ON_3dPoint> run) const -> void {
        const auto batches = run.size() / lanes;
        const auto rest = run.subspan(batches * lanes);
        std::ranges::for_each(std::views::indices(batches), [&](std::size_t batch) {
            const auto points = run.subspan(batch * lanes).template first<lanes>();
            const auto coordinate = [points](auto member) {
                std::array<double, lanes> values{};
                std::ranges::transform(points, values.begin(), member);
                return std::bit_cast<simd_double8>(values);
            };
            const auto [xs, ys, zs] = place(std::array{coordinate(&ON_3dPoint::x), coordinate(&ON_3dPoint::y), coordinate(&ON_3dPoint::z)});
            std::ranges::for_each(std::views::indices(lanes), [&](std::size_t lane) { points[lane] = ON_3dPoint{xs[lane], ys[lane], zs[lane]}; });
        });
        std::ranges::transform(rest, rest.begin(), [this](ON_3dPoint point) { return MorphPoint(point); });
    }

    template <typename Lane>
    auto place(const std::array<Lane, 3>& world) const -> std::array<Lane, 3> {
        const auto& [xs, ys, zs] = world;
        const auto& [to_u, to_v, to_w, _] = world_to_unit;
        const auto unit = [&](const std::array<double, 4>& row) { return row[0] * xs + row[1] * ys + row[2] * zs + row[3]; };
        return blend(counts[2], unit(to_w), [&](int layer) {
            return blend(counts[1], unit(to_v), [&](int line) {
                const auto cv = std::span{weighted}.subspan(static_cast<std::size_t>(counts[0]) * static_cast<std::size_t>(layer * counts[1] + line));
                return blend(counts[0], unit(to_u), [&](int step) -> const ON_3dPoint& { return cv[static_cast<std::size_t>(step)]; });
            });
        });
    }

    template <typename Lane>
    static auto blend(int count, Lane at, std::invocable<int> auto weighted_at) -> std::array<Lane, 3> {
        struct Partial {
            Lane x;
            Lane y;
            Lane z;
            Lane power;
        };

        const Lane rest = 1.0 - at;
        const auto [sum_x, sum_y, sum_z, _] = std::ranges::fold_left(std::views::indices(count), Partial{.x = {}, .y = {}, .z = {}, .power = Lane{} + 1.0}, [&](const Partial& held, int index) {
            const auto& [weighted_x, weighted_y, weighted_z] = weighted_at(index);
            return Partial{
                .x = simd_muladd(held.x, rest, held.power * weighted_x),
                .y = simd_muladd(held.y, rest, held.power * weighted_y),
                .z = simd_muladd(held.z, rest, held.power * weighted_z),
                .power = held.power * at,
            };
        });
        return {sum_x, sum_y, sum_z};
    }
};

auto morph_points(const ON_SpaceMorph& morph, std::span<ON_3dPoint> points) -> void {
    const auto* const batched = dynamic_cast<const Batched_morph*>(&morph);
    batched != nullptr ? batched->morph_all(points) : static_cast<void>(std::ranges::transform(points, points.begin(), [&](ON_3dPoint point) { return morph.MorphPoint(point); }));
}

struct Sequence_morph final : Batched_morph {
    std::vector<std::reference_wrapper<const ON_SpaceMorph>> morphs;

    explicit Sequence_morph(std::vector<std::reference_wrapper<const ON_SpaceMorph>> parts)
        : morphs{std::move(parts)} {}

    auto MorphPoint(ON_3dPoint point) const -> ON_3dPoint override {
        return std::ranges::fold_left(morphs, point, [](ON_3dPoint current, const ON_SpaceMorph& morph) { return morph.MorphPoint(current); });
    }

    auto morph_all(std::span<ON_3dPoint> points) const -> void override {
        std::ranges::for_each(morphs, [points](const ON_SpaceMorph& morph) { morph_points(morph, points); });
    }

    auto IsIdentity(const ON_BoundingBox& box) const -> bool override {
        return std::ranges::all_of(morphs, [&](const ON_SpaceMorph& morph) { return morph.IsIdentity(box); });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto valid_points(const auto& points) -> bool {
    return std::transform_reduce(
        points.begin(), points.end(), true, std::bit_and<bool>{}, [](const auto& point) static { return ON_IS_VALID(point.x) && ON_IS_VALID(point.y) && ON_IS_VALID(point.z); });
}

// --- [DEFINITIONS]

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

auto held_control(const ON_MorphControl& control) -> std::expected<std::unique_ptr<ON_SpaceMorph>, Refusal> {
    auto morph = std::make_unique<Control_morph>(control);
    return require(morph->control.GetCageMorph(*morph), Refusal::invalid).transform([&] { return std::unique_ptr<ON_SpaceMorph>{std::move(morph)}; });
}

auto lattice(const rasm_rhino_morph_lattice& args) -> std::expected<std::unique_ptr<ON_SpaceMorph>, Refusal> {
    const auto counts = std::to_array(args.cv_count);
    const auto transform = std::bit_cast<ON_Xform>(args.world_to_unit);
    int value_count{};
    return require(std::ranges::min(counts) >= 2 && transform.IsAffine(), Refusal::invalid)
        .and_then([&] { return require(!ckd_mul(&value_count, counts[0], counts[1]) && !ckd_mul(&value_count, value_count, counts[2]), Refusal::out_of_range); })
        .and_then([&] { return require(std::cmp_equal(value_count, args.count), Refusal::mismatched); })
        .and_then([&] { return elements_of(args.points, args.count); })
        .and_then([&](std::span<const rasm_rhino_point> points) {
            return require(valid_points(points), Refusal::invalid).transform([&] { return std::make_unique<Lattice_morph>(transform, counts, points); });
        })
        .and_then([](std::unique_ptr<Lattice_morph> morph) {
            return require(valid_points(morph->weighted), Refusal::out_of_range).transform([&] { return std::unique_ptr<ON_SpaceMorph>{std::move(morph)}; });
        });
}

auto sequence(const rasm_rhino_morph_sequence& args) -> std::expected<std::unique_ptr<ON_SpaceMorph>, Refusal> {
    return elements_of(args.morphs, args.count)
        .and_then([](std::span<const void* const> parts) { return decode_each(parts, [](const void* raw) { return present(static_cast<const ON_SpaceMorph*>(raw), Refusal::invalid); }); })
        .transform([](std::vector<std::reference_wrapper<const ON_SpaceMorph>> parts) -> std::unique_ptr<ON_SpaceMorph> { return std::make_unique<Sequence_morph>(std::move(parts)); });
}

auto make(const rasm_rhino_morph_definition& definition) -> std::expected<std::unique_ptr<ON_SpaceMorph>, Refusal> {
    const auto& source = definition.source;
    return visit_enumerator(definition.kind,
        Overloaded{
            [&](magic_enum::enum_constant<rasm_rhino_morph_kind_bend>) { return bend(source.bend); },
            [&](magic_enum::enum_constant<rasm_rhino_morph_kind_flow>) { return flow(source.flow); },
            [&](magic_enum::enum_constant<rasm_rhino_morph_kind_control>) { return geometry_of<ON_MorphControl>(source.control).and_then(held_control); },
            [&](magic_enum::enum_constant<rasm_rhino_morph_kind_lattice>) { return lattice(source.lattice); },
            [&](magic_enum::enum_constant<rasm_rhino_morph_kind_sequence>) { return sequence(source.sequence); },
        });
}

// --- [SUBJECTS]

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
    return require(valid_points(input), Refusal::invalid).and_then([&] {
        std::array<std::byte, 2U * lanes * sizeof(ON_3dPoint)> inline_points{};
        std::pmr::monotonic_buffer_resource arena{inline_points.data(), inline_points.size()};
        std::pmr::vector<ON_3dPoint> points{std::from_range, input | std::views::transform(std::bit_cast<ON_3dPoint, rasm_rhino_point>), &arena};
        morph_points(morph, points);
        return require(valid_points(points), Refusal::invalid).transform([&] { std::ranges::transform(points, output.begin(), std::bit_cast<rasm_rhino_point, ON_3dPoint>); });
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
