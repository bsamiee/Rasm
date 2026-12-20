#include "rhino/modeling/deformation/morphs.h"

#include <dispatch/dispatch.h>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"

namespace rhino::modeling {

namespace {

// --- [POINTS]

auto valid_prefix(std::span<const rhino_point> points) -> std::size_t {
    const auto end = std::ranges::find_if_not(points, [](const rhino_point& point) static { return std::bit_cast<ON_3dPoint>(point).IsValid(); });
    return static_cast<std::size_t>(end - points.begin());
}

// --- [MODELS] --------------------------------------------------------------------------

struct Control_morph {
    ON_MorphControl control;
    ON_CageMorph morph;

    explicit Control_morph(const ON_MorphControl& source)
        : control{source}, morph{} {}
};

struct Lattice_morph final : ON_BezierCageMorph {
    static constexpr int dimension = sizeof(ON_3dPoint) / sizeof(double);

    auto Ev1Der(ON_3dPoint at, ON_3dPoint& point, ON_3dVector& dr, ON_3dVector& ds, ON_3dVector& dt) const -> bool override {
        const auto& world_to_unit = WorldToUnitCube();
        const auto unit = world_to_unit * at;
        std::array<double, dimension*(dimension + 1UZ)> samples{};
        const auto derivative = [&](std::size_t axis) { return ON_3dVector{std::span{samples}.subspan(axis * dimension).data()}; };
        const auto evaluated = BezierCage().Evaluate(unit.x, unit.y, unit.z, 1, dimension, samples.data());
        const ON_Xform jacobian = ON_Xform{ON_3dPoint::Origin, derivative(1), derivative(2), derivative(3)} * world_to_unit;
        point = ON_3dPoint{samples.data()};
        dr = jacobian * ON_3dVector::XAxis;
        ds = jacobian * ON_3dVector::YAxis;
        dt = jacobian * ON_3dVector::ZAxis;
        return evaluated && point.IsValid() && dr.IsValid() && ds.IsValid() && dt.IsValid();
    }
};

struct Step {
    std::shared_ptr<const ON_SpaceMorph> source;
    bool independent;
};

struct Morph {
    std::variant<std::array<Step, 1>, std::vector<Step>> operation;

    template <typename Native>
    explicit Morph(std::shared_ptr<Native> single)
        : operation{std::array{Step{.source = std::move(single), .independent = std::same_as<Native, Lattice_morph>}}} {}

    explicit Morph(std::vector<Step> sequence)
        : operation{std::move(sequence)} {}

    auto steps() const [[clang::lifetimebound]] -> std::span<const Step> {
        return operation.visit([](const auto& parts) static -> std::span<const Step> { return parts; });
    }
};

struct Configured final : ON_SpaceMorph {
    std::span<const Step> steps;

    Configured(const Morph& morph [[clang::lifetimebound]], rhino_morph_settings settings)
        : steps{morph.steps()} {
        SetTolerance(settings.tolerance);
        SetPreserveStructure(settings.preserve_structure);
        SetQuickPreview(settings.quick_preview);
    }

    auto MorphPoint(ON_3dPoint point) const -> ON_3dPoint override {
        return std::ranges::fold_left(steps, point, [](ON_3dPoint current, const Step& step) static { return current.IsValid() ? step.source->MorphPoint(current) : ON_3dPoint::UnsetPoint; });
    }

    auto Morph4dPoint(ON_4dPoint point) const -> ON_4dPoint override {
        return std::ranges::fold_left(steps, point, [](ON_4dPoint current, const Step& step) static { return current.IsValid() ? step.source->Morph4dPoint(current) : current; });
    }

    auto MorphVector(ON_3dPoint tail, ON_3dVector vector) const -> ON_3dVector override {
        const auto apply_steps = [&] {
            const auto [origin, direction] = std::ranges::fold_left(steps.first(steps.size() - 1U), std::pair{tail, vector}, [](const auto& state, const Step& step) static {
                const auto& [at, offset] = state;
                return at.IsValid() && offset.IsValid() ? std::pair{step.source->MorphPoint(at), step.source->MorphVector(at, offset)} : state;
            });
            return origin.IsValid() && direction.IsValid() ? steps.back().source->MorphVector(origin, direction) : ON_3dVector::UnsetVector;
        };
        return steps.empty() ? vector : apply_steps();
    }

    auto Ev1Der(ON_3dPoint at, ON_3dPoint& point, ON_3dVector& dr, ON_3dVector& ds, ON_3dVector& dt) const -> bool override {
        const auto initial = std::optional{std::pair{at, ON_Xform::IdentityTransformation}};
        const auto result = std::ranges::fold_left(steps, initial, [](const auto& previous, const Step& step) static {
            return previous.and_then([&](const auto& frame) {
                ON_3dPoint image;
                ON_3dVector du;
                ON_3dVector dv;
                ON_3dVector dw;
                return step.source->Ev1Der(frame.first, image, du, dv, dw) && image.IsValid() && du.IsValid() && dv.IsValid() && dw.IsValid()
                           ? std::optional{std::pair{image, ON_Xform{ON_3dPoint::Origin, du, dv, dw} * frame.second}}
                           : std::nullopt;
            });
        });
        std::ranges::for_each(result, [&](const auto& frame) {
            point = frame.first;
            dr = frame.second * ON_3dVector::XAxis;
            ds = frame.second * ON_3dVector::YAxis;
            dt = frame.second * ON_3dVector::ZAxis;
        });
        return result.has_value();
    }

    auto IsIdentity(const ON_BoundingBox& box) const -> bool override {
        return std::ranges::all_of(steps, [&](const Step& step) { return step.source->IsIdentity(box); });
    }

    auto apply(std::span<const rhino_point> points, std::span<rhino_point> output) const -> std::size_t {
        const auto place = [this](rhino_point point) { return std::bit_cast<rhino_point>(MorphPoint(std::bit_cast<ON_3dPoint>(point))); };
        const auto parallel = [&] {
            dispatch_apply(points.size(), DISPATCH_APPLY_AUTO, ^(std::size_t index) {
                output[index] = values::unpooled_catch([](rhino_status) static { return std::bit_cast<rhino_point>(ON_3dPoint::UnsetPoint); }, [&] { return place(points[index]); });
            });
            return valid_prefix(output);
        };
        const auto serial = [&] {
            const auto indices = std::views::indices(points.size());
            const auto refused = std::ranges::find_if_not(indices, [&](std::size_t index) {
                const auto placed = place(points[index]);
                output[index] = placed;
                return std::bit_cast<ON_3dPoint>(placed).IsValid();
            });
            return static_cast<std::size_t>(refused - indices.begin());
        };
        return points.size() > 1U && std::ranges::all_of(steps, &Step::independent) ? parallel() : serial();
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLANES]

auto orthonormal_plane(const ON_3dPoint& origin, const ON_3dVector& dx, const ON_3dVector& dy) -> std::optional<ON_Plane> {
    const bool spans = origin.IsValid() && dx.IsValid() && dy.IsValid() && !dx.IsTiny() && !dy.IsTiny() && ON_CrossProduct(dx.UnitVector(), dy.UnitVector()).Length() > ON_ZERO_TOLERANCE;
    ON_Plane reconstructed;
    return spans && reconstructed.CreateFromFrame(origin, dx, dy) && reconstructed.IsValid() ? std::optional{reconstructed} : std::nullopt;
}

auto morph_plane(const ON_SpaceMorph& morph, const ON_Plane& source) -> std::expected<ON_Plane, values::Rhino_error> {
    ON_3dPoint evaluated = ON_3dPoint::UnsetPoint;
    ON_3dVector dr;
    ON_3dVector ds;
    ON_3dVector dt;
    const bool differentiated = morph.Ev1Der(source.origin, evaluated, dr, ds, dt);
    const ON_3dPoint origin = differentiated && evaluated.IsValid() ? evaluated : morph.MorphPoint(source.origin);
    const double step = std::max(morph.Tolerance(), ON_SQRT_EPSILON * std::max(1.0, source.origin.MaximumCoordinate()));
    const auto tangent = [&](const ON_3dVector& axis) { return differentiated ? axis.x * dr + axis.y * ds + axis.z * dt : morph.MorphVector(source.origin, step * axis) / step; };
    return values::present(orthonormal_plane(origin, tangent(source.xaxis), tangent(source.yaxis)), values::Rhino_error::declined);
}

// --- [DEFINITIONS]

template <std::derived_from<ON_SpaceMorph> Native, typename... Args>
auto configure(std::invocable<Native&> auto initialize, const Args&... args) -> std::expected<Morph, values::Rhino_error> {
    auto morph = std::make_shared<Native>(args...);
    return std::invoke(initialize, *morph).transform([&] { return Morph{std::move(morph)}; });
}

auto flow(const rhino_morph_flow& args) -> std::expected<Morph, values::Rhino_error> {
    const auto surface = values::decode_optional(values::borrowed(static_cast<const ON_Object*>(args.surface)), [](const ON_Object& lent) static { return values::as<ON_Surface>(lent); });
    const std::array directions{std::bit_cast<ON_3dVector>(args.origin_up), std::bit_cast<ON_3dVector>(args.target_up)};
    const auto ups = std::ranges::all_of(directions, &ON_3dVector::IsUnset) ? std::nullopt : std::optional{directions};
    return values::build_from(
        [&](const ON_Curve& from, const ON_Curve& to, std::optional<std::reference_wrapper<const ON_Surface>> on) {
            return configure<CRhinoFlowSpaceMorph>([&](CRhinoFlowSpaceMorph& morph) {
                morph.FlowInit(&from, args.reverse_origin, &to, args.reverse_target, args.prevent_stretching, on ? &on->get() : nullptr);
                const auto radii = std::bit_cast<ON_Interval>(args.radii);
                return values::require(morph.m_fastflow_crv_from && morph.m_fastflow_crv_to && (!on || morph.m_fastflow_srf_to)
                                           && (!ups || std::ranges::all_of(*ups, [](const ON_3dVector& up) static { return up.IsValid() && !up.IsTiny(); }))
                                           && (radii.IsEmptyInterval() || (radii.IsValid() && radii.IsIncreasing() && ON_IsValidPositiveNumber(radii[0]) && morph.SetRadii(radii[0], radii[1]))),
                    values::Rhino_error::invalid)
                    .transform([&] {
                        morph.m_bStairlike = ups.has_value();
                        std::ranges::for_each(ups, [&](const auto& axes) {
                            morph.m_fastflow_from_up = axes.front().UnitVector();
                            morph.m_fastflow_to_up = axes.back().UnitVector();
                        });
                    });
            });
        },
        values::as<ON_Curve>(args.origin),
        values::as<ON_Curve>(args.target),
        surface);
}

auto stretch(const rhino_morph_stretch& args) -> std::expected<Morph, values::Rhino_error> {
    return values::line_of(args.axis).and_then([&](const ON_Line& axis) {
        return configure<CRhinoStretchSpaceMorph>([&](CRhinoStretchSpaceMorph& morph) {
            morph.m_stretch_axis = axis;
            const auto factor = [&morph](const auto& end) { return morph.GetStretchFactor(end); };
            return values::visit_enumerator(args.kind,
                values::Overloaded{
                    [&](magic_enum::enum_constant<rhino_stretch_reach_kind_point>) { return values::point_of(args.reach.point).transform(factor); },
                    [&](magic_enum::enum_constant<rhino_stretch_reach_kind_length>) { return values::valid(args.reach.length).transform(factor); }
                })
                .and_then([&morph](double scale) { return values::require(morph.SetStretchFactor(scale) && morph.IsValid(), values::Rhino_error::invalid); });
        });
    });
}

auto lattice(const rhino_morph_lattice& args) -> std::expected<Morph, values::Rhino_error> {
    const auto& [columns, rows, layers] = args.cv_count;
    const auto transform = std::bit_cast<ON_Xform>(args.world_to_unit);
    return values::require(std::ranges::min(args.cv_count) >= 2 && transform.IsValid() && transform.IsAffine(), values::Rhino_error::invalid)
        .and_then([&] { return values::product_of(args.cv_count, Lattice_morph::dimension); })
        .and_then([&](int capacity) { return values::require(std::cmp_equal(capacity / Lattice_morph::dimension, args.count), values::Rhino_error::mismatched); })
        .and_then([&] { return values::elements_of(args.points, args.count); })
        .and_then([&](std::span<const rhino_point> points) {
            return configure<Lattice_morph>([&](Lattice_morph& morph) {
                ON_BezierCage cage;
                return values::require(cage.Create(Lattice_morph::dimension, false, columns, rows, layers), values::Rhino_error::out_of_memory)
                    .and_then([&] {
                        return values::each(std::views::indices(static_cast<int>(points.size())), [&](int index) {
                            const auto point = std::bit_cast<ON_3dPoint>(points[static_cast<std::size_t>(index)]);
                            return values::require(point.IsValid() && cage.SetCV(index % columns, index / columns % rows, index / columns / rows, point), values::Rhino_error::invalid);
                        });
                    })
                    .and_then([&] {
                        static_cast<void>(morph.SetXform(transform));
                        return values::require(morph.SetBezierCage(cage), values::Rhino_error::failed);
                    });
            });
        });
}

auto make(const rhino_morph_definition& definition) -> std::expected<Morph, values::Rhino_error> {
    const auto& source = definition.source;
    return values::visit_enumerator(definition.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_morph_kind_bend>) {
                const auto& args = source.bend;
                return values::build_from(
                    [&](ON_Line spine, ON_3dPoint through) {
                        return configure<CRhinoBendSpaceMorph>([&](CRhinoBendSpaceMorph& morph) {
                            morph.m_bStraightEnd = args.straight;
                            morph.m_bSymmetric = args.symmetric;
                            morph.SetNonAttenuated(args.non_attenuated);
                            return values::require(morph.SetSpine(spine) && morph.SetArc(through, args.angle_degrees) && morph.IsValid(), values::Rhino_error::invalid);
                        });
                    },
                    values::line_of(args.spine),
                    values::point_of(args.through));
            },
            [&](magic_enum::enum_constant<rhino_morph_kind_flow>) { return flow(source.flow); },
            [&](magic_enum::enum_constant<rhino_morph_kind_control>) {
                return values::as<ON_MorphControl>(source.control).and_then([](const ON_MorphControl& control) static {
                    auto owned = std::make_shared<Control_morph>(control);
                    return values::require(owned->control.GetCageMorph(owned->morph), values::Rhino_error::invalid).transform([&] {
                        const auto* const morph = &owned->morph;
                        return Morph{std::shared_ptr<const ON_CageMorph>{std::move(owned), morph}};
                    });
                });
            },
            [&](magic_enum::enum_constant<rhino_morph_kind_lattice>) { return lattice(source.lattice); },
            [&](magic_enum::enum_constant<rhino_morph_kind_sequence>) {
                const auto& [morphs, count] = source.sequence;
                return values::elements_of(morphs, count).and_then([](std::span<const void* const> parts) static {
                    std::vector<Step> steps;
                    steps.reserve(parts.size());
                    return values::each(parts, [&](const void* _Nullable raw) {
                        return values::present(static_cast<const Morph*>(raw), values::Rhino_error::invalid).transform([&](const Morph& part) { steps.append_range(part.steps()); });
                    }).transform([&] { return Morph{std::move(steps)}; });
                });
            },
            [&](magic_enum::enum_constant<rhino_morph_kind_twist>) {
                const auto& args = source.twist;
                return values::build_from(
                    [&](const ON_Line& axis, double angle) {
                        auto morph = std::make_shared<CRhinoTwistSpaceMorph>();
                        morph->m_twist_axis = axis;
                        morph->m_twist_angle = angle;
                        morph->m_bInfiniteTwist = args.infinite;
                        return Morph{std::move(morph)};
                    },
                    values::line_of(args.axis),
                    values::valid(args.angle));
            },
            [&](magic_enum::enum_constant<rhino_morph_kind_stretch>) { return stretch(source.stretch); },
            [&](magic_enum::enum_constant<rhino_morph_kind_mesh_cage>) {
                const auto& [reference, target] = source.mesh_cage;
                return values::build_from(
                    [](const ON_Mesh& from, const ON_Mesh& to) static { return Morph{std::make_shared<CRhinoMeshCageMorph>(from, to)}; }, values::as<ON_Mesh>(reference), values::as<ON_Mesh>(target));
            }
        });
}

// --- [SUBJECTS]

auto refusal_at(std::optional<std::size_t&> refused) {
    return [refused](std::size_t at) {
        return [refused, at](values::Rhino_error refusal) {
            std::ranges::for_each(refused, [at](std::size_t& out) { out = at; });
            return refusal;
        };
    };
}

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

auto morph_subjects(const Morph& source, rhino_morph_settings settings, const rhino_morph_subjects& given, std::optional<std::size_t&> refused) -> std::expected<void, values::Rhino_error> {
    const Configured morph{source, settings};
    const auto report = refusal_at(refused);
    const auto transport = [&](auto* records, auto move) {
        return values::elements_of(records, given.count).and_then([&](auto rows) {
            return values::each(std::views::enumerate(rows), [&](const auto& entry) {
                const auto& [index, subject] = entry;
                return std::invoke(move, subject)
                    .transform([&](const auto& moved) { subject = moved; })
                    .transform_error(report(static_cast<std::size_t>(index)));
            });
        });
    };
    return values::visit_enumerator(given.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_morph_subject_kind_points>) {
                return values::elements_of(given.data.points, given.count).and_then([&](std::span<rhino_point> points) {
                    const auto complete = [&](std::size_t count) { return values::require(count == points.size(), values::Rhino_error::invalid).transform_error(report(count)); };
                    const auto publish = [&](auto staged) { return complete(morph.apply(points, staged)).transform([&] { std::ranges::copy(staged, points.begin()); }); };
                    return complete(valid_prefix(points)).and_then([&] { return points.size() == 1U ? publish(std::array<rhino_point, 1>{}) : publish(std::vector<rhino_point>(points.size())); });
                });
            },
            [&](magic_enum::enum_constant<rhino_morph_subject_kind_planes>) {
                return transport(given.data.planes, [&](const rhino_plane& plane) {
                    return values::plane_of(plane).and_then(std::bind_front(morph_plane, std::cref(morph))).transform(values::plane_record);
                });
            },
            [&](magic_enum::enum_constant<rhino_morph_subject_kind_vectors>) {
                return transport(given.data.vectors, [&](const rhino_morph_vector& vector) {
                    return values::build_from([&](ON_3dPoint tail, ON_3dVector direction) { return values::check(morph.MorphVector(tail, direction)); },
                        values::point_of(vector.tail),
                        values::check(std::bit_cast<ON_3dVector>(vector.direction)))
                        .transform([&](ON_3dVector direction) { return rhino_morph_vector{.tail = vector.tail, .direction = std::bit_cast<rhino_vector>(direction)}; });
                });
            },
            [&](magic_enum::enum_constant<rhino_morph_subject_kind_geometries>) {
                return values::elements_of(given.data.geometries, given.count).and_then([&](std::span<void* const> objects) { return morph_geometry(morph, objects, report); });
            }
        });
}

auto morph_copies(const Configured& morph, std::span<const void* const> objects, const rhino_owned_rows& receiver, std::optional<std::size_t&> refused) -> std::expected<void, values::Rhino_error> {
    const auto report = refusal_at(refused);
    const auto indices = std::views::indices(objects.size());
    return values::traverse(indices, [&](std::size_t at) {
        return values::as<ON_Geometry>(objects[at])
            .and_then([&](const ON_Geometry& geometry) {
                return values::modify(std::unique_ptr<ON_Geometry>{geometry.Duplicate()}, [&morph](ON_Geometry& copy) { return values::require(copy.Morph(morph), values::Rhino_error::declined); });
            })
            .transform_error(report(at));
    }).and_then([&](std::vector<std::unique_ptr<ON_Geometry>> copies) { return values::deliver_owned(receiver, indices | std::ranges::to<std::vector>(), std::span{copies}); });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_morph_create(const rhino_morph_definition* definition, void* _Nullable* _Nonnull morph) noexcept {
    return values::boundary(
        values::borrowed(morph),
        [](const rhino_morph_definition& given) static { return make(given).transform([](Morph source) static { return std::make_unique<Morph>(std::move(source)); }); },
        values::borrowed(definition));
}

extern "C" void rhino_morph_destroy(void* _Nullable morph) noexcept { std::default_delete<Morph>{}(static_cast<Morph*>(morph)); }

extern "C" rhino_status rhino_morph_apply(const void* morph, rhino_morph_settings settings, const rhino_morph_subjects* subjects, size_t* _Nullable refused) noexcept {
    const auto batch = values::borrowed(subjects);
    const auto reported = values::borrowed(refused);
    std::ranges::for_each(reported, [&](std::size_t& out) { out = batch.transform(&rhino_morph_subjects::count).value_or(0UZ); });
    return values::boundary(
        [&](const Morph& source, const rhino_morph_subjects& given) { return values::valid(settings.tolerance).and_then([&](double) { return morph_subjects(source, settings, given, reported); }); },
        values::borrowed(static_cast<const Morph*>(morph)),
        batch);
}

extern "C" rhino_status rhino_morph_apply_copies(
    const void* morph, rhino_morph_settings settings, const void* _Nullable const* _Nullable geometries, size_t count, rhino_owned_rows copies, size_t* _Nullable refused) noexcept {
    const auto reported = values::borrowed(refused);
    std::ranges::for_each(reported, [count](std::size_t& out) { out = count; });
    return values::boundary(
        [&](const Morph& source, const rhino_owned_rows& receiver) {
            return values::build_from([&](std::span<const void* const> given, double) { return morph_copies(Configured{source, settings}, given, receiver, reported); },
                values::elements_of(geometries, count),
                values::valid(settings.tolerance));
        },
        values::borrowed(static_cast<const Morph*>(morph)),
        values::receiver_of(copies));
}

}
