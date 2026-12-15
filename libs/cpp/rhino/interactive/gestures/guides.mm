#include "rhino/interactive/gestures/guides.h"

#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>

#include "rhino/interactive/gestures/constraints.hpp"
#include "rhino/interactive/lists/motions.h"
#include "rhino/interactive/scene/model.hpp"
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

// --- [MODELS] --------------------------------------------------------------------------

struct Kind_fields {
    rasm_rhino_getter_kind kind;
    std::uint32_t flags;
    bool points;
    bool tasks;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIELDS]

constexpr std::array kind_fields{
    Kind_fields{
        .kind = rasm_rhino_getter_kind_point,
        .flags = rasm_rhino_guide_flags_through_base
                 | rasm_rhino_guide_flags_projects_snaps
                 | rasm_rhino_guide_flags_shaded_meshes
                 | rasm_rhino_guide_flags_immediate_timeout
                 | rasm_rhino_guide_flags_off_object,
        .points = true,
        .tasks = false
    },
    Kind_fields{.kind = rasm_rhino_getter_kind_object, .flags = rasm_rhino_guide_flags_immediate_timeout | rasm_rhino_guide_flags_ignores_history_dependents, .points = false, .tasks = false},
    Kind_fields{.kind = rasm_rhino_getter_kind_cancel, .flags = rasm_rhino_guide_flags_none, .points = false, .tasks = true}
};

static_assert(scene::indexed(kind_fields, &Kind_fields::kind));

auto fits(const rasm_rhino_getter_guide& guide, const Kind_fields& taken) -> std::expected<void, values::Rhino_error> {
    const bool points = guide.geometry != nullptr || guide.constraint != nullptr || guide.base_object != nullptr || guide.excluded != nullptr || guide.draw_bounds != nullptr
                        || guide.preview.units != nullptr || guide.preview.count != 0U;
    return values::require((std::to_underlying(guide.flags) & ~taken.flags) == 0U && (taken.points || !points) && (taken.tasks || guide.concurrent_tasks == 0), values::Rhino_error::mismatched);
}

auto time_out(CRhinoGet& getter, const rasm_rhino_getter_guide& guide) -> void {
    const auto timed = [&] { return magic_enum::enum_flags_test(guide.flags, rasm_rhino_guide_flags_immediate_timeout) ? std::optional<CRhinoGet&>{getter} : std::nullopt; };
    std::ranges::for_each(timed(), [](CRhinoGet& waiting) { waiting.SetImmediateTimeout(); });
}

// --- [POINTS]

auto settings_of(const rasm_rhino_getter_guide& guide) -> std::expected<Settings, values::Rhino_error> {
    return values::build_from(
        [&guide](Constraint constraint, std::optional<CRhinoObjRef> base_object, std::optional<CRhinoObjRef> excluded, std::optional<ON_BoundingBox> bounds) {
            return Settings{
                .constraint = std::move(constraint),
                .base_object = std::move(base_object),
                .excluded = std::move(excluded),
                .draw_bounds = bounds,
                .flags = values::held_flags(constraint_flags | std::views::transform([&guide](const auto& row) {
                    return values::Row{.encoded = row.decoded, .decoded = magic_enum::enum_flags_test(guide.flags, row.encoded)};
                }))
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
    return values::build_from(
        [&](const Settings& settings, const ON_wString& preview) {
            return aid(settings, getter).transform([&] {
                getter.SetStringPreview(preview);
                time_out(getter, guide);
            });
        },
        settings_of(guide),
        values::wide_text(guide.preview));
}

// --- [OBJECTS]

auto guide_object(CRhinoGetObject& getter, const rasm_rhino_getter_guide& guide) -> std::expected<void, values::Rhino_error> {
    getter.EnableIgnoreHistoryDependents(magic_enum::enum_flags_test(guide.flags, rasm_rhino_guide_flags_ignores_history_dependents));
    time_out(getter, guide);
    return {};
}

// --- [WAITS]

auto guide_cancel(CRhinoGetCancel& getter, const rasm_rhino_getter_guide& guide) -> std::expected<void, values::Rhino_error> {
    return values::require(guide.concurrent_tasks >= 0, values::Rhino_error::out_of_range).transform([&] {
        const auto limit = [&guide] { return guide.concurrent_tasks > 0 ? std::optional{guide.concurrent_tasks} : std::nullopt; };
        std::ranges::for_each(limit(), [&getter](std::int32_t tasks) { getter.SetMaxConcurrentTasks(tasks); });
    });
}

// --- [KINDS]

template <typename Getter>
auto guided(void* getter, const rasm_rhino_getter_guide& guide, auto (*set)(Getter&, const rasm_rhino_getter_guide&)->std::expected<void, values::Rhino_error>)
    -> std::expected<void, values::Rhino_error> {
    return values::present(static_cast<Getter*>(getter), values::Rhino_error::invalid).and_then([&](Getter& held) {
        return fits(guide, kind_fields[guide.kind]).and_then([&] { return set(held, guide); });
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
                        [&](magic_enum::enum_constant<rasm_rhino_getter_kind_point>) { return guided(getter, stated, guide_point); },
                        [&](magic_enum::enum_constant<rasm_rhino_getter_kind_object>) { return guided(getter, stated, guide_object); },
                        [&](magic_enum::enum_constant<rasm_rhino_getter_kind_cancel>) { return guided(getter, stated, guide_cancel); }
                    });
            });
        },
        values::borrowed(guide));
}

extern "C" rasm_rhino_status rasm_rhino_number_option_add(void* getter, const rasm_rhino_number_option* option, int32_t* index) noexcept {
    return values::boundary(
        values::borrowed(index),
        [](CRhinoGet& held, const rasm_rhino_number_option& stated) {
            return values::build_from(
                [&](const ON_wString& english, const ON_wString& localized, double& value, rasm_rhino_number_format format) {
                    const int added =
                        held.AddCommandOptionNumber(CRhinoCommandOptionName{english.Array(), localized.Array()}, &value, nullptr, false, stated.range.t0, stated.range.t1, static_cast<int>(format));
                    return values::require(added > 0, values::Rhino_error::declined).transform([added] { return added; });
                },
                values::wide_text(stated.english),
                values::wide_text(stated.localized),
                values::present(stated.value, values::Rhino_error::invalid),
                values::enumerator_of(stated.format));
        },
        values::borrowed(static_cast<CRhinoGet*>(getter)),
        values::borrowed(option));
}

}
