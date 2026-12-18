#include "rhino/modeling/deformation/morphs.h"

#include <dispatch/dispatch.h>
#include <magic_enum/magic_enum.hpp>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"

namespace rhino::modeling {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t lanes = sizeof(simd_double8) / sizeof(double);
constexpr std::size_t run_length = 128 * lanes;

// --- [MODELS] --------------------------------------------------------------------------

struct Configured final : ON_SpaceMorph {
    std::reference_wrapper<const ON_SpaceMorph> source;

    Configured(const ON_SpaceMorph& morph [[clang::lifetimebound]], rhino_morph_settings settings)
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
    virtual auto morph_all(std::span<rhino_point> points) const -> void = 0;

    static auto each_point(const ON_SpaceMorph& morph, std::span<rhino_point> points) -> void {
        std::ranges::transform(points, points.begin(), [&morph](rhino_point point) { return std::bit_cast<rhino_point>(morph.MorphPoint(std::bit_cast<ON_3dPoint>(point))); });
    }

    static auto morph_points(const ON_SpaceMorph& morph, std::span<rhino_point> points) -> void {
        const auto batched = values::borrowed(dynamic_cast<const Batched_morph*>(&morph));
        batched ? batched->morph_all(points) : each_point(morph, points);
    }
};

struct Lattice_morph final : Batched_morph {
    std::array<std::array<double, 4>, 4> world_to_unit;
    std::array<int, 3> counts;
    std::vector<ON_3dPoint> weighted;

    Lattice_morph(const ON_Xform& transform, std::array<int, 3> cv_counts, std::span<const rhino_point> points)
        : world_to_unit{std::bit_cast<std::array<std::array<double, 4>, 4>>(transform)}, counts{cv_counts}, weighted{[&] {
              const auto coefficients = [](int count) {
                  return std::views::indices(count) | std::views::transform([count](int at) { return ON_BinomialCoefficient(at, count - 1 - at); }) | std::ranges::to<std::vector>();
              };
              const auto [u, v, w] = std::array{coefficients(cv_counts[0]), coefficients(cv_counts[1]), coefficients(cv_counts[2])};
              const auto scale = [&](std::size_t at) { return u[at % u.size()] * v[at / u.size() % v.size()] * w[at / (u.size() * v.size())]; };
              return std::views::zip_transform([](double factor, const rhino_point& point) static { return factor * std::bit_cast<ON_3dPoint>(point); },
                         std::views::indices(u.size() * v.size() * w.size()) | std::views::transform(scale),
                         points)
                     | std::ranges::to<std::vector>();
          }()} {}

    auto MorphPoint(ON_3dPoint point) const -> ON_3dPoint override { return std::bit_cast<ON_3dPoint>(place(std::array{point.x, point.y, point.z})); }

    auto morph_all(std::span<rhino_point> points) const -> void override {
        dispatch_apply((points.size() + run_length - 1) / run_length, DISPATCH_APPLY_AUTO, ^(std::size_t run) {
            const auto held = points.subspan(run * run_length);
            morph_run(held.first(std::min(held.size(), run_length)));
        });
    }

private:
    auto morph_run(std::span<rhino_point> run) const -> void {
        const auto batches = run.size() / lanes;
        std::ranges::for_each(std::views::indices(batches), [&](std::size_t batch) {
            const auto points = run.subspan(batch * lanes).template first<lanes>();
            const auto coordinate = [points](auto member) {
                std::array<double, lanes> values{};
                std::ranges::transform(points, values.begin(), member);
                return std::bit_cast<simd_double8>(values);
            };
            const auto [xs, ys, zs] = place(std::array{coordinate(&rhino_point::x), coordinate(&rhino_point::y), coordinate(&rhino_point::z)});
            std::ranges::for_each(std::views::indices(lanes), [&](std::size_t lane) { points[lane] = rhino_point{.x = xs[lane], .y = ys[lane], .z = zs[lane]}; });
        });
        each_point(*this, run.subspan(batches * lanes));
    }

    template <typename Lane>
    auto place(const std::array<Lane, 3>& world) const -> std::array<Lane, 3> {
        const auto& [xs, ys, zs] = world;
        const auto& [to_u, to_v, to_w, _] = world_to_unit;
        const auto unit = [&](const std::array<double, 4>& row) { return row[0] * xs + row[1] * ys + row[2] * zs + row[3]; };
        const auto [u, v, w] = std::array{unit(to_u), unit(to_v), unit(to_w)};
        return blend(counts[2], w, [&](int layer) {
            return blend(counts[1], v, [&](int line) {
                const auto cv = std::span{weighted}.subspan(static_cast<std::size_t>(counts[0]) * static_cast<std::size_t>(layer * counts[1] + line));
                return blend(counts[0], u, [&](int step) -> const ON_3dPoint& { return cv[static_cast<std::size_t>(step)]; });
            });
        });
    }

    template <typename Lane>
    static auto blend(int count, Lane at, std::invocable<int> auto weighted_at) -> std::array<Lane, 3> {
        const Lane rest = 1.0 - at;
        const auto [sum_x, sum_y, sum_z, _] = std::ranges::fold_left(std::views::indices(count), std::array<Lane, 4>{Lane{}, Lane{}, Lane{}, Lane{} + 1.0}, [&](const auto& held, int index) {
            const auto& [x, y, z, power] = held;
            const auto& [weighted_x, weighted_y, weighted_z] = weighted_at(index);
            return std::array{simd_muladd(x, rest, power * weighted_x), simd_muladd(y, rest, power * weighted_y), simd_muladd(z, rest, power * weighted_z), power * at};
        });
        return {sum_x, sum_y, sum_z};
    }
};

struct Sequence_morph final : Batched_morph {
    std::vector<std::shared_ptr<const ON_SpaceMorph>> morphs;

    explicit Sequence_morph(std::vector<std::shared_ptr<const ON_SpaceMorph>> parts)
        : morphs{std::move(parts)} {}

    auto MorphPoint(ON_3dPoint point) const -> ON_3dPoint override {
        return std::ranges::fold_left(morphs, point, [](ON_3dPoint current, const auto& morph) { return current.IsValid() ? morph->MorphPoint(current) : ON_3dPoint::UnsetPoint; });
    }

    auto morph_all(std::span<rhino_point> points) const -> void override {
        std::vector<std::uint8_t> failed(points.size(), 0U);
        std::ranges::for_each(morphs, [&](const auto& morph) {
            morph_points(*morph, points);
            std::ranges::for_each(std::views::indices(points.size()), [&](std::size_t at) {
                if (failed[at] != 0U || !std::bit_cast<ON_3dPoint>(points[at]).IsValid()) {
                    failed[at] = 1U;
                    points[at] = std::bit_cast<rhino_point>(ON_3dPoint::UnsetPoint);
                }
            });
        });
    }

    auto IsIdentity(const ON_BoundingBox& box) const -> bool override {
        return std::ranges::all_of(morphs, [&](const auto& morph) { return morph->IsIdentity(box); });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CHECKS]

auto valid_point(const rhino_point& point) -> bool { return std::bit_cast<ON_3dPoint>(point).IsValid(); }

auto orthonormal_plane(const ON_3dPoint& origin, const ON_3dVector& dx, const ON_3dVector& dy) -> std::optional<ON_Plane> {
    const ON_3dVector normal = ON_CrossProduct(dx, dy);
    const bool spans =
        origin.IsValid() && dx.IsValid() && dy.IsValid() && !dx.IsTiny() && !dy.IsTiny() && normal.IsValid() && !normal.IsTiny() && normal.Length() > ON_ZERO_TOLERANCE * dx.Length() * dy.Length();
    ON_Plane reconstructed;
    return spans && reconstructed.CreateFromFrame(origin, dx, dy) && reconstructed.IsValid() ? std::optional{reconstructed} : std::nullopt;
}

auto morph_plane(const ON_SpaceMorph& morph, const ON_Plane& source, double tolerance) -> std::expected<ON_Plane, values::Rhino_error> {
    ON_3dPoint evaluated = ON_3dPoint::UnsetPoint;
    ON_3dVector dr;
    ON_3dVector ds;
    ON_3dVector dt;
    const bool differentiated = morph.Ev1Der(source.origin, evaluated, dr, ds, dt);
    // The default SDK derivative can leave the evaluated point unset on success.
    const ON_3dPoint origin = differentiated && evaluated.IsValid() ? evaluated : morph.MorphPoint(source.origin);
    const auto jacobian = [&] {
        const ON_3dVector dx = source.xaxis.x * dr + source.xaxis.y * ds + source.xaxis.z * dt;
        const ON_3dVector dy = source.yaxis.x * dr + source.yaxis.y * ds + source.yaxis.z * dt;
        return orthonormal_plane(origin, dx, dy);
    };
    const auto finite_difference = [&] {
        return orthonormal_plane(origin, morph.MorphVector(source.origin, source.xaxis), morph.MorphVector(source.origin, source.yaxis)).or_else([&] {
            const double step = std::max(tolerance, 1.0e-4);
            const ON_3dPoint tip_x = morph.MorphPoint(source.origin + step * source.xaxis);
            const ON_3dPoint tip_y = morph.MorphPoint(source.origin + step * source.yaxis);
            return tip_x.IsValid() && tip_y.IsValid() ? orthonormal_plane(origin, tip_x - origin, tip_y - origin) : std::nullopt;
        });
    };
    return values::present(differentiated ? jacobian() : finite_difference(), values::Rhino_error::declined);
}

// --- [DEFINITIONS]

auto bend(const rhino_morph_bend& args) -> std::expected<std::shared_ptr<const ON_SpaceMorph>, values::Rhino_error> {
    return values::build_from(
        [&](ON_Line spine, ON_3dPoint through) {
            auto morph = std::make_shared<CRhinoBendSpaceMorph>();
            morph->m_bStraightEnd = args.straight;
            morph->m_bSymmetric = args.symmetric;
            morph->SetNonAttenuated(args.non_attenuated);
            return values::require(morph->SetSpine(spine) && morph->SetArc(through, args.angle_degrees) && morph->IsValid(), values::Rhino_error::invalid).transform([&] {
                return std::shared_ptr<const ON_SpaceMorph>{std::move(morph)};
            });
        },
        values::line_of(args.spine),
        values::point_of(args.through));
}

auto flow(const rhino_morph_flow& args) -> std::expected<std::shared_ptr<const ON_SpaceMorph>, values::Rhino_error> {
    const auto surface = values::decode_optional(values::borrowed(static_cast<const ON_Object*>(args.surface)), [](const ON_Object& lent) { return values::as<ON_Surface>(lent); });
    const std::array ups{std::bit_cast<ON_3dVector>(args.origin_up), std::bit_cast<ON_3dVector>(args.target_up)};
    const bool stairlike = !std::ranges::all_of(ups, &ON_3dVector::IsUnset);
    return values::build_from(
        [&](const ON_Curve& from, const ON_Curve& to, std::optional<std::reference_wrapper<const ON_Surface>> on) {
            auto morph = std::make_shared<CRhinoFlowSpaceMorph>();
            morph->FlowInit(&from, args.reverse_origin, &to, args.reverse_target, args.prevent_stretching, on ? &on->get() : nullptr);
            const auto radii = std::bit_cast<ON_Interval>(args.radii);
            return values::require(morph->m_fastflow_crv_from && morph->m_fastflow_crv_to && (!on || morph->m_fastflow_srf_to)
                                       && (!stairlike || std::ranges::all_of(ups, [](const ON_3dVector& up) static { return up.IsValid() && !up.IsTiny(); }))
                                       && (radii.IsEmptyInterval() || (radii.IsValid() && radii.IsIncreasing() && ON_IsValidPositiveNumber(radii[0]) && morph->SetRadii(radii[0], radii[1]))),
                values::Rhino_error::invalid)
                .transform([&] {
                    morph->m_bStairlike = stairlike;
                    const auto set_ups = [&] {
                        morph->m_fastflow_from_up = ups[0].UnitVector();
                        morph->m_fastflow_to_up = ups[1].UnitVector();
                    };
                    constexpr auto skip = [] static noexcept {};
                    stairlike ? set_ups() : skip();
                    return std::shared_ptr<const ON_SpaceMorph>{std::move(morph)};
                });
        },
        values::as<ON_Curve>(args.origin),
        values::as<ON_Curve>(args.target),
        surface);
}

auto twist(const rhino_morph_twist& args) -> std::expected<std::shared_ptr<const ON_SpaceMorph>, values::Rhino_error> {
    return values::build_from(
        [&args](const ON_Line& axis, double angle) {
            auto morph = std::make_shared<CRhinoTwistSpaceMorph>();
            morph->m_twist_axis = axis;
            morph->m_twist_angle = angle;
            morph->m_bInfiniteTwist = args.infinite;
            return std::shared_ptr<const ON_SpaceMorph>{std::move(morph)};
        },
        values::line_of(args.axis),
        values::valid(args.angle));
}

auto stretch(const rhino_morph_stretch& args) -> std::expected<std::shared_ptr<const ON_SpaceMorph>, values::Rhino_error> {
    return values::line_of(args.axis).and_then([&args](const ON_Line& axis) {
        auto morph = std::make_shared<CRhinoStretchSpaceMorph>();
        morph->m_stretch_axis = axis;
        return values::visit_enumerator(args.kind,
            values::Overloaded{
                [&](magic_enum::enum_constant<rhino_stretch_reach_kind_point>) {
                    return values::point_of(args.reach.point).transform([&morph](const ON_3dPoint& end) { return morph->GetStretchFactor(end); });
                },
                [&](magic_enum::enum_constant<rhino_stretch_reach_kind_length>) {
                    return values::valid(args.reach.length).transform([&morph](double length) { return morph->GetStretchFactor(length); });
                }
            })
            .and_then([&morph](double factor) { return values::require(morph->SetStretchFactor(factor) && morph->IsValid(), values::Rhino_error::invalid); })
            .transform([&morph] { return std::shared_ptr<const ON_SpaceMorph>{std::move(morph)}; });
    });
}

auto mesh_cage(const rhino_morph_mesh_cage& args) -> std::expected<std::shared_ptr<const ON_SpaceMorph>, values::Rhino_error> {
    return values::build_from([](const ON_Mesh& reference, const ON_Mesh& target) static -> std::shared_ptr<const ON_SpaceMorph> { return std::make_shared<CRhinoMeshCageMorph>(reference, target); },
        values::as<ON_Mesh>(args.reference),
        values::as<ON_Mesh>(args.target));
}

auto held_control(const ON_MorphControl& control) -> std::expected<std::shared_ptr<const ON_SpaceMorph>, values::Rhino_error> {
    auto morph = std::make_shared<Control_morph>(control);
    return values::require(morph->control.GetCageMorph(*morph), values::Rhino_error::invalid).transform([&] { return std::shared_ptr<const ON_SpaceMorph>{std::move(morph)}; });
}

auto lattice(const rhino_morph_lattice& args) -> std::expected<std::shared_ptr<const ON_SpaceMorph>, values::Rhino_error> {
    const auto counts = std::to_array(args.cv_count);
    const auto transform = std::bit_cast<ON_Xform>(args.world_to_unit);
    return values::require(std::ranges::min(counts) >= 2 && transform.IsValid() && transform.IsAffine(), values::Rhino_error::invalid)
        .and_then([&] { return values::product_of(counts); })
        .and_then([&](int value_count) { return values::require(std::cmp_equal(value_count, args.count), values::Rhino_error::mismatched); })
        .and_then([&] { return values::elements_of(args.points, args.count); })
        .and_then([&](std::span<const rhino_point> points) {
            return values::require(std::ranges::all_of(points, valid_point), values::Rhino_error::invalid).transform([&] { return std::make_shared<Lattice_morph>(transform, counts, points); });
        })
        .and_then([](std::shared_ptr<Lattice_morph> morph) {
            return values::require(std::ranges::all_of(morph->weighted, &ON_3dPoint::IsValid), values::Rhino_error::out_of_range).transform([&] {
                return std::shared_ptr<const ON_SpaceMorph>{std::move(morph)};
            });
        });
}

auto sequence(const rhino_morph_sequence& args) -> std::expected<std::shared_ptr<const ON_SpaceMorph>, values::Rhino_error> {
    return values::elements_of(args.morphs, args.count)
        .and_then([](std::span<const void* const> parts) {
            return values::traverse(parts, [](const void* _Nullable raw) {
                return values::present(static_cast<const std::shared_ptr<const ON_SpaceMorph>*>(raw), values::Rhino_error::invalid).transform([](const std::shared_ptr<const ON_SpaceMorph>& part) {
                    return part;
                });
            });
        })
        .transform([](std::vector<std::shared_ptr<const ON_SpaceMorph>> parts) -> std::shared_ptr<const ON_SpaceMorph> { return std::make_shared<Sequence_morph>(std::move(parts)); });
}

auto make(const rhino_morph_definition& definition) -> std::expected<std::shared_ptr<const ON_SpaceMorph>, values::Rhino_error> {
    const auto& source = definition.source;
    return values::visit_enumerator(definition.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_morph_kind_bend>) { return bend(source.bend); },
            [&](magic_enum::enum_constant<rhino_morph_kind_flow>) { return flow(source.flow); },
            [&](magic_enum::enum_constant<rhino_morph_kind_control>) { return values::as<ON_MorphControl>(source.control).and_then(held_control); },
            [&](magic_enum::enum_constant<rhino_morph_kind_lattice>) { return lattice(source.lattice); },
            [&](magic_enum::enum_constant<rhino_morph_kind_sequence>) { return sequence(source.sequence); },
            [&](magic_enum::enum_constant<rhino_morph_kind_twist>) { return twist(source.twist); },
            [&](magic_enum::enum_constant<rhino_morph_kind_stretch>) { return stretch(source.stretch); },
            [&](magic_enum::enum_constant<rhino_morph_kind_mesh_cage>) { return mesh_cage(source.mesh_cage); }
        });
}

// --- [SUBJECTS]

auto morph_geometry(const ON_SpaceMorph& morph, std::span<void* const> objects, std::invocable<std::size_t> auto refusal_at) -> std::expected<void, values::Rhino_error> {
    const auto indices = std::views::indices(objects.size());
    return values::traverse(indices, [&](std::size_t at) {
        return values::present(static_cast<ON_Object*>(objects[at]), values::Rhino_error::invalid)
            .and_then([](ON_Object& object) { return values::present(ON_Geometry::Cast(&object), values::Rhino_error::mismatched); })
            .transform_error(refusal_at(at));
    }).and_then([&](const std::vector<std::reference_wrapper<ON_Geometry>>& geometries) {
        return values::each(indices, [&](std::size_t at) { return values::require(geometries[at].get().Morph(morph), values::Rhino_error::declined).transform_error(refusal_at(at)); });
    });
}

auto morph_subjects(const ON_SpaceMorph& source, rhino_morph_settings settings, const rhino_morph_subjects& given, std::size_t& refused) -> std::expected<void, values::Rhino_error> {
    const auto refusal_at = [&refused](std::size_t at) {
        return [&refused, at](values::Rhino_error refusal) {
            refused = at;
            return refusal;
        };
    };
    return values::visit_enumerator(given.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_morph_subject_kind_points>) {
                return values::elements_of(given.data.points, given.count).and_then([&](std::span<rhino_point> points) {
                    const auto valid = [&](std::span<const rhino_point> batch) {
                        const auto first = std::ranges::find_if_not(batch, valid_point);
                        return values::require(first == batch.end(), values::Rhino_error::invalid).transform_error(refusal_at(static_cast<std::size_t>(first - batch.begin())));
                    };
                    return valid(points).and_then([&] {
                        const auto publish = [&](auto staged) {
                            Batched_morph::morph_points(source, staged);
                            return valid(staged).transform([&] { std::ranges::copy(staged, points.begin()); });
                        };
                        return points.size() == 1U ? publish(std::array{points.front()}) : publish(std::vector(std::from_range, points));
                    });
                });
            },
            [&](magic_enum::enum_constant<rhino_morph_subject_kind_planes>) {
                return values::elements_of(given.data.planes, given.count).and_then([&](std::span<rhino_plane> planes) {
                    const Configured morph{source, settings};
                    return values::each(std::views::indices(planes.size()), [&](std::size_t at) {
                        return values::plane_of(planes[at])
                            .and_then([&](const ON_Plane& plane) { return morph_plane(morph, plane, settings.tolerance); })
                            .transform([&](const ON_Plane& reconstructed) { planes[at] = values::plane_record(reconstructed); })
                            .transform_error(refusal_at(at));
                    });
                });
            },
            [&](magic_enum::enum_constant<rhino_morph_subject_kind_geometries>) {
                return values::elements_of(given.data.geometries, given.count).and_then([&](std::span<void* const> objects) {
                    return morph_geometry(Configured{source, settings}, objects, refusal_at);
                });
            }
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_morph_create(const rhino_morph_definition* definition, void* _Nullable* _Nonnull morph) noexcept {
    return values::boundary(
        values::borrowed(morph),
        [](const rhino_morph_definition& given) {
            return make(given).transform([](std::shared_ptr<const ON_SpaceMorph> source) { return std::make_unique<std::shared_ptr<const ON_SpaceMorph>>(std::move(source)); });
        },
        values::borrowed(definition));
}

extern "C" void rhino_morph_destroy(void* _Nullable morph) noexcept { std::default_delete<std::shared_ptr<const ON_SpaceMorph>>{}(static_cast<std::shared_ptr<const ON_SpaceMorph>*>(morph)); }

extern "C" rhino_status rhino_morph_apply(const void* morph, rhino_morph_settings settings, const rhino_morph_subjects* subjects, size_t* _Nullable refused) noexcept {
    const auto batch = values::borrowed(subjects);
    std::size_t unreported{};
    const auto reported = values::borrowed(refused);
    auto& index = reported ? *reported : unreported;
    index = batch ? batch->count : 0U;
    return values::boundary(
        [&](const auto& source, const rhino_morph_subjects& given) { return values::valid(settings.tolerance).and_then([&](double) { return morph_subjects(*source, settings, given, index); }); },
        values::borrowed(static_cast<const std::shared_ptr<const ON_SpaceMorph>*>(morph)),
        batch);
}

}
