#include "rhino/interactive/gestures/guides.h"

#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>

#include "rhino/interactive/gestures/constraints.hpp"
#include "rhino/interactive/lists/motions.h"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::interactive::gestures {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array constraint_flags{
    values::Row{.encoded = rasm_rhino_guide_flags_through_base, .decoded = rasm_rhino_drag_flags_through_base},
    values::Row{.encoded = rasm_rhino_guide_flags_projects_snaps, .decoded = rasm_rhino_drag_flags_projects_snaps},
    values::Row{.encoded = rasm_rhino_guide_flags_shaded_meshes, .decoded = rasm_rhino_drag_flags_shaded_meshes},
    values::Row{.encoded = rasm_rhino_guide_flags_off_object, .decoded = rasm_rhino_drag_flags_off_object}
};

constexpr std::uint32_t point_flags =
    rasm_rhino_guide_flags_through_base | rasm_rhino_guide_flags_projects_snaps | rasm_rhino_guide_flags_shaded_meshes | rasm_rhino_guide_flags_immediate_timeout | rasm_rhino_guide_flags_off_object;

constexpr std::uint32_t object_flags = rasm_rhino_guide_flags_immediate_timeout | rasm_rhino_guide_flags_ignores_history_dependents;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIELDS]

auto has_point_fields(const rasm_rhino_getter_guide& guide) -> bool {
    return guide.geometry != nullptr || guide.constraint != nullptr || guide.base_object != nullptr || guide.excluded != nullptr || guide.draw_bounds != nullptr || guide.preview.units != nullptr
           || guide.preview.count != 0U;
}

auto fits(const rasm_rhino_getter_guide& guide, std::uint32_t flags, bool pointed, bool limited) -> std::expected<void, values::Rhino_error> {
    return values::require((std::to_underlying(guide.flags) & ~flags) == 0U && (pointed || !has_point_fields(guide)) && (limited || guide.concurrent_tasks == 0), values::Rhino_error::mismatched);
}

auto time_out(CRhinoGet& getter, const rasm_rhino_getter_guide& guide) -> void {
    const auto timed = [&] { return magic_enum::enum_flags_test(guide.flags, rasm_rhino_guide_flags_immediate_timeout) ? std::optional<CRhinoGet&>{getter} : std::nullopt; };
    std::ranges::for_each(timed(), [](CRhinoGet& waiting) { waiting.SetImmediateTimeout(); });
}

// --- [POINTS]

auto settings_of(const rasm_rhino_getter_guide& guide) -> std::expected<Settings, values::Rhino_error> {
    return values::build_from(
        [&guide](Constraint constraint, std::optional<CRhinoObjRef> base_object, std::optional<CRhinoObjRef> excluded, std::optional<ON_BoundingBox> bounds) {
            auto stated = constraint_flags
                          | std::views::filter([&guide](const auto& row) { return magic_enum::enum_flags_test(guide.flags, row.encoded); })
                          | std::views::transform([](const auto& row) { return std::to_underlying(row.decoded); });
            return Settings{
                .constraint = std::move(constraint),
                .base_object = std::move(base_object),
                .excluded = std::move(excluded),
                .draw_bounds = bounds,
                .flags = static_cast<rasm_rhino_drag_flags>(std::ranges::fold_left(stated, 0U, std::bit_or{}))
            };
        },
        values::borrowed(guide.constraint)
            .transform([&guide](const rasm_rhino_constraint& stated) {
                return constraint_of(stated,
                    [&guide] { return values::as<ON_Geometry>(guide.geometry).transform([](const ON_Geometry& lent) { return std::shared_ptr<const ON_Geometry>{std::shared_ptr<void>{}, &lent}; }); });
            })
            .value_or(std::expected<Constraint, values::Rhino_error>{}),
        values::borrowed(guide.base_object).transform(values::reference_of).value_or(std::expected<std::optional<CRhinoObjRef>, values::Rhino_error>{}),
        values::borrowed(guide.excluded)
            .transform([](const rasm_rhino_object& object) static {
                return values::reference_of({.object = object, .component = std::bit_cast<rasm_rhino_component_index>(ON_COMPONENT_INDEX::UnsetComponentIndex)});
            })
            .value_or(std::expected<std::optional<CRhinoObjRef>, values::Rhino_error>{}),
        values::decode_optional(values::borrowed(guide.draw_bounds), [](const rasm_rhino_bounding_box& box) static { return values::check(std::bit_cast<ON_BoundingBox>(box)); }));
}

auto guide_point(CRhinoGetPoint& getter, const rasm_rhino_getter_guide& guide) -> std::expected<void, values::Rhino_error> {
    return fits(guide, point_flags, true, false).and_then([&] {
        return values::build_from(
            [&](const Settings& settings, const ON_wString& preview) {
                return apply_constraint(settings, getter).transform([&] {
                    std::ranges::for_each(settings.base_object, [&getter](const CRhinoObjRef& object) { getter.SetBaseObjRef(object); });
                    std::ranges::for_each(settings.excluded.and_then([](const CRhinoObjRef& object) { return values::borrowed(object.Object()); }),
                        [&getter](const CRhinoObject& object) { getter.ProhibitObjectSnap(&object); });
                    std::ranges::for_each(settings.draw_bounds, [&getter](const ON_BoundingBox& bounds) { getter.SetDynamicDrawBounds(bounds); });
                    getter.SetDrawsShadedMeshes(settings.sets(rasm_rhino_drag_flags_shaded_meshes));
                    getter.SetStringPreview(preview);
                    time_out(getter, guide);
                });
            },
            settings_of(guide),
            values::wide_text(guide.preview));
    });
}

// --- [OBJECTS]

auto guide_object(CRhinoGetObject& getter, const rasm_rhino_getter_guide& guide) -> std::expected<void, values::Rhino_error> {
    return fits(guide, object_flags, false, false).transform([&] {
        getter.EnableIgnoreHistoryDependents(magic_enum::enum_flags_test(guide.flags, rasm_rhino_guide_flags_ignores_history_dependents));
        time_out(getter, guide);
    });
}

// --- [WAITS]

auto guide_cancel(CRhinoGetCancel& getter, const rasm_rhino_getter_guide& guide) -> std::expected<void, values::Rhino_error> {
    return fits(guide, rasm_rhino_guide_flags_none, false, true).and_then([&guide] { return values::require(guide.concurrent_tasks >= 0, values::Rhino_error::out_of_range); }).transform([&] {
        const auto limit = [&guide] { return guide.concurrent_tasks > 0 ? std::optional{guide.concurrent_tasks} : std::nullopt; };
        std::ranges::for_each(limit(), [&getter](std::int32_t tasks) { getter.SetMaxConcurrentTasks(tasks); });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_getter_guide_set(void* getter, const rasm_rhino_getter_guide* guide) noexcept {
    return values::boundary(
        [getter](const rasm_rhino_getter_guide& stated) {
            return values::flag_set_of(stated.flags).and_then([&](rasm_rhino_guide_flags) {
                return values::visit_enumerator(stated.kind,
                    values::Overloaded{
                        [&](magic_enum::enum_constant<rasm_rhino_getter_kind_point>) {
                            return values::present(static_cast<CRhinoGetPoint*>(getter), values::Rhino_error::invalid).and_then([&stated](CRhinoGetPoint& held) { return guide_point(held, stated); });
                        },
                        [&](magic_enum::enum_constant<rasm_rhino_getter_kind_object>) {
                            return values::present(static_cast<CRhinoGetObject*>(getter), values::Rhino_error::invalid).and_then([&stated](CRhinoGetObject& held) {
                                return guide_object(held, stated);
                            });
                        },
                        [&](magic_enum::enum_constant<rasm_rhino_getter_kind_cancel>) {
                            return values::present(static_cast<CRhinoGetCancel*>(getter), values::Rhino_error::invalid).and_then([&stated](CRhinoGetCancel& held) {
                                return guide_cancel(held, stated);
                            });
                        }
                    });
            });
        },
        values::borrowed(guide));
}

}
