#include "morphs.h"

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
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/traversal.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/geometry.h"
#include "rhino/geometry.hpp"

using data::outcomes::borrowed;
using data::outcomes::Overloaded;
using data::outcomes::traverse;

// --- [TYPES] ---------------------------------------------------------------------------

struct rhino_morph {
    std::vector<std::shared_ptr<const ON_SpaceMorph>> steps;
};

namespace rhino::modeling {

namespace {

struct Called_morph final : ON_SpaceMorph {
    rhino_morph_function function{};

    auto MorphPoint(ON_3dPoint point) const -> ON_3dPoint override { return std::bit_cast<ON_3dPoint>(function.place(function.context, std::bit_cast<rhino_point>(point))); }
};

struct Control_morph {
    ON_MorphControl control;
    ON_CageMorph morph;

    explicit Control_morph(const ON_MorphControl& source)
        : control{source}, morph{} {}
};

struct Configured_morph final : ON_SpaceMorph {
    std::span<const std::shared_ptr<const ON_SpaceMorph>> steps;

    Configured_morph(const rhino_morph& morph [[clang::lifetimebound]], rhino_morph_settings settings)
        : steps{morph.steps} {
        SetTolerance(settings.tolerance);
        SetPreserveStructure(settings.preserve_structure);
        SetQuickPreview(settings.quick_preview);
    }

    auto MorphPoint(ON_3dPoint point) const -> ON_3dPoint override {
        return std::ranges::fold_left(steps, point, [](ON_3dPoint at, const auto& step) static { return at.IsValid() ? step->MorphPoint(at) : ON_3dPoint::UnsetPoint; });
    }

    auto MorphVector(ON_3dPoint tail, ON_3dVector vector) const -> ON_3dVector override {
        const auto carried = [&] {
            const auto [at, direction] = std::ranges::fold_left(steps.first(steps.size() - 1U), std::pair{tail, vector}, [](const auto& held, const auto& step) static {
                const auto& [origin, offset] = held;
                return origin.IsValid() && offset.IsValid() ? std::pair{step->MorphPoint(origin), step->MorphVector(origin, offset)} : held;
            });
            return at.IsValid() && direction.IsValid() ? steps.back()->MorphVector(at, direction) : ON_3dVector::UnsetVector;
        };
        return steps.empty() ? vector : carried();
    }

    auto IsIdentity(const ON_BoundingBox& box) const -> bool override {
        return std::ranges::all_of(steps, [&box](const auto& step) { return step->IsIdentity(box); });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DEFINITIONS]

template <std::derived_from<ON_SpaceMorph> Native>
auto configure(std::invocable<Native&> auto initialize) -> std::expected<std::shared_ptr<const ON_SpaceMorph>, values::Rhino_error> {
    auto morph = std::make_shared<Native>();
    return std::invoke(initialize, *morph).transform([&morph] { return std::shared_ptr<const ON_SpaceMorph>{std::move(morph)}; });
}

auto flow(const rhino_morph_flow& args) -> std::expected<std::shared_ptr<const ON_SpaceMorph>, values::Rhino_error> {
    const auto surface = values::decode_optional(borrowed(static_cast<const ON_Object*>(args.surface)), [](const ON_Object& lent) static { return values::as<ON_Surface>(lent); });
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

auto step_of(const rhino_morph_definition& definition) -> std::expected<std::shared_ptr<const ON_SpaceMorph>, values::Rhino_error> {
    const auto& source = definition.source;
    return values::visit_enumerator(definition.kind,
        Overloaded{
            [&](magic_enum::enum_constant<rhino_morph_kind_host>) {
                return values::present(static_cast<const ON_SpaceMorph*>(source.host), values::Rhino_error::invalid).transform([](const ON_SpaceMorph& lent) static {
                    return std::shared_ptr<const ON_SpaceMorph>{std::shared_ptr<void>{}, &lent};
                });
            },
            [&](magic_enum::enum_constant<rhino_morph_kind_function>) {
                return configure<Called_morph>([&](Called_morph& morph) {
                    morph.function = source.function;
                    return values::require(source.function.place != nullptr, values::Rhino_error::invalid);
                });
            },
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
                    return values::require(owned->control.GetCageMorph(owned->morph), values::Rhino_error::invalid).transform([&owned] {
                        const auto* const morph = &owned->morph;
                        return std::shared_ptr<const ON_SpaceMorph>{std::move(owned), morph};
                    });
                });
            }
        });
}

}

extern "C" rhino_status rhino_morph_create(const rhino_morph_definition* _Nullable parts, size_t count, rhino_morph* _Nullable* _Nonnull morph) noexcept {
    return values::boundary(borrowed(morph), [=] {
        return values::elements_of(parts, count)
            .and_then([](std::span<const rhino_morph_definition> given) static { return traverse(given, step_of); })
            .transform([](std::vector<std::shared_ptr<const ON_SpaceMorph>> steps) static { return std::make_unique<rhino_morph>(std::move(steps)); });
    });
}

extern "C" void rhino_morph_destroy(rhino_morph* _Nullable morph) noexcept { std::default_delete<rhino_morph>{}(morph); }

// --- [APPLICATION]

extern "C" rhino_status rhino_morph_points_apply(const rhino_morph* morph, rhino_point* _Nullable points, size_t count) noexcept {
    return values::boundary(
        [=](const rhino_morph& source) {
            return values::elements_of(points, count).transform([&source](std::span<rhino_point> rows) {
                const Configured_morph chain{source, {}};
                std::ranges::transform(rows, rows.begin(), [&chain](const rhino_point& point) { return std::bit_cast<rhino_point>(chain.MorphPoint(std::bit_cast<ON_3dPoint>(point))); });
            });
        },
        borrowed(morph));
}

extern "C" rhino_status rhino_morph_geometry_apply(const rhino_morph* morph, rhino_morph_settings settings, void* geometry) noexcept {
    return values::boundary(
        [settings](const rhino_morph& source, ON_Object& lent) {
            return values::build_from([&](double, ON_Geometry& held) { return values::require(held.Morph(Configured_morph{source, settings}), values::Rhino_error::declined); },
                values::valid(settings.tolerance),
                values::present(ON_Geometry::Cast(&lent), values::Rhino_error::mismatched));
        },
        borrowed(morph),
        borrowed(static_cast<ON_Object*>(geometry)));
}

}
