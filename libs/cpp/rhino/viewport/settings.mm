#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <bit>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"
#include "rhino/viewport/displays.hpp"
#include "rhino/viewport/pipelines.h"

namespace rhino::viewport {

// --- [SERVICES] ------------------------------------------------------------------------

struct Settings {
    struct Change {
        rhino_viewport_flags field;
        unsigned serial;
        std::function<std::expected<void, values::Rhino_error>()> undo;

        auto matches(const Change& other) const noexcept -> bool { return field == other.field && serial == other.serial; }
    };

    Settings() { active.push_back(this); }

    Settings(Settings&&) = delete("the active viewport scopes refer to their original addresses");
    auto operator=(Settings&&) -> Settings& = delete("the active viewport scopes refer to their original addresses");

    ~Settings() {
        values::contain([this] { return restore(); });
    }

    auto restore() noexcept -> std::expected<void, values::Rhino_error> {
        const auto revert = [this](std::expected<void, values::Rhino_error> result, Change& current) {
            const auto following = std::ranges::next(std::ranges::find(active, this), 1, active.end());
            auto later = std::ranges::subrange(following, active.end()) | std::views::transform(&Settings::changes) | std::views::join;
            const auto successor = std::ranges::find_if(later, std::bind_front(&Change::matches, std::cref(current)));
            const auto undone = successor == later.end() ? values::pooled_catch(values::outcome_of, current.undo) : values::all().transform([&] { successor->undo = std::move(current.undo); });
            return result ? undone : result;
        };
        const auto outcome = std::ranges::fold_left(changes | std::views::reverse, values::all(), revert);
        changes.clear();
        std::erase(active, this);
        return outcome;
    }

    auto remember(rhino_viewport_flags field, auto& target, auto revert) -> void {
        const auto serial = target.RuntimeSerialNumber();
        changes.emplace_back(field, serial, [serial, undo = std::move(revert)] {
            return values::borrowed(std::remove_reference_t<decltype(target)>::FromRuntimeSerialNumber(serial))
                .transform([&](auto& host) { return values::build_from([&] { return std::invoke(undo, host); }); })
                .value_or(values::all());
        });
    }

    auto apply(rhino_viewport_flags field, auto& target, auto saved, auto write, const auto& value) -> std::expected<void, values::Rhino_error> {
        remember(field, target, std::bind_back(write, std::move(saved)));
        return std::invoke(write, target, value);
    }

    [[clang::no_destroy]] static inline constinit std::vector<Settings*> active{};
    std::vector<Change> changes;
    std::vector<rhino_object> objects;
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto draw_list(std::span<const rhino_object> objects) -> std::expected<ObjectArray, values::Rhino_error> {
    return values::traverse(objects, values::object_of).and_then([](const auto& resolved) static {
        return values::simple_array_of(resolved, [](const CRhinoObject& object) static { return &object; });
    });
}

auto set_objects(Settings& held, CRhinoDisplayPipeline& pipeline, const rhino_viewport_settings& request) -> std::expected<void, values::Rhino_error> {
    constexpr auto field = rhino_viewport_flags_objects;
    return values::elements_of(request.objects, request.object_count).and_then([&](auto objects) {
        return draw_list(objects).transform([&](const ObjectArray& listed) {
            const auto previous = std::ranges::find_last_if(Settings::active, [serial = pipeline.RuntimeSerialNumber()](const Settings* scope) {
                return std::ranges::any_of(scope->changes, [serial](const Settings::Change& change) { return change.field == field && change.serial == serial; });
            });
            held.objects.assign_range(objects);
            held.remember(field, pipeline, [prior = previous.empty() ? std::vector<rhino_object>{} : previous.front()->objects](CRhinoDisplayPipeline& target) {
                const auto resolved = draw_list(prior);
                const ObjectArray empty;
                target.SetCustomDrawList(resolved ? *resolved : empty);
                return values::all(resolved);
            });
            pipeline.SetCustomDrawList(listed);
        });
    });
}

auto change_settings(Settings& held, CRhinoViewport& viewport, const rhino_viewport_settings& request) -> std::expected<void, values::Rhino_error> {
    const auto pipeline = [&](auto operation) { return pipeline_of(viewport).and_then(operation); };
    const auto change = [&](rhino_viewport_flags field) -> std::expected<void, values::Rhino_error> {
        switch (field) {
        case rhino_viewport_flags_objects:
            return pipeline([&](CRhinoDisplayPipeline& target) { return set_objects(held, target, request); });
        case rhino_viewport_flags_level_of_detail:
            return pipeline([&](CRhinoDisplayPipeline& target) {
                held.remember(field, target, [level = target.m_nLOD](CRhinoDisplayPipeline& host) {
                    return values::require(level == 0U ? host.ResetLevelOfDetail() : host.SetLevelOfDetail(level), values::Rhino_error::declined);
                });
                return values::require(target.SetLevelOfDetail(request.level_of_detail), values::Rhino_error::declined);
            });
        case rhino_viewport_flags_samples:
            return pipeline([&](CRhinoDisplayPipeline& target) {
                return values::present(target.Engine(), values::Rhino_error::declined).and_then([&](CRhinoDisplayEngine& engine) {
                    const auto write = [identity = &engine](CRhinoDisplayPipeline& host, int samples) {
                        return values::require(host.Engine() == identity && identity->SetMultiSampleMode(samples), values::Rhino_error::declined);
                    };
                    return held.apply(field, target, engine.GetMultiSampleMode(), write, request.samples);
                });
            });
        case rhino_viewport_flags_model_pose:
            return values::check(std::bit_cast<ON_Xform>(request.model_pose)).transform([&](const ON_Xform& pose) {
                ON_Xform prior;
                viewport.GetModelXform(prior);
                held.remember(field, viewport, [prior](CRhinoViewport& host) { host.SetModelXform(prior); });
                viewport.SetModelXform(pose);
            });
        case rhino_viewport_flags_marked_pose:
            return values::check(std::bit_cast<ON_Xform>(request.marked_pose)).transform([&](const ON_Xform& pose) {
                ON_Xform prior;
                int mark{};
                viewport.GetMarkedObjectXform(&mark, prior);
                held.remember(field, viewport, [prior, mark](CRhinoViewport& host) { host.SetMarkedObjectXform(mark, prior); });
                viewport.SetMarkedObjectXform(request.mark, pose);
            });
        case rhino_viewport_flags_frame_rate:
            return pipeline([&](CRhinoDisplayPipeline& target) {
                return values::positive(request.frame_rate).and_then([&](double rate) {
                    const auto write = [](CRhinoDisplayPipeline& host, double value) static { return values::require(host.SetDesiredFrameRate(value), values::Rhino_error::declined); };
                    return held.apply(field, target, target.m_dDesiredFrameRate, write, rate);
                });
            });
        case rhino_viewport_flags_downgrade:
            return pipeline([&](CRhinoDisplayPipeline& target) {
                held.remember(field, target, [enabled = target.DynamicDisplayDowngradeEnabled()](CRhinoDisplayPipeline& host) { host.EnableDynamicDisplayDowngrade(enabled); });
                target.EnableDynamicDisplayDowngrade(request.downgrade);
                return values::all();
            });
        case rhino_viewport_flags_none:
            return {};
        }
        return std::unexpected{values::Rhino_error::invalid};
    };
    constexpr auto fields = magic_enum::enum_values<rhino_viewport_flags, magic_enum::as_flags<>>();
    return values::each(fields | std::views::filter([&](auto field) { return magic_enum::enum_flags_test(request.flags, field); }), change);
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto restore_settings(const std::shared_ptr<Settings>& held) noexcept -> std::expected<void, values::Rhino_error> { return held->restore(); }

auto apply_settings(Displays& displays, const rhino_viewport_settings& settings) -> std::expected<rhino_handle, values::Rhino_error> {
    return values::flag_set_of(settings.flags).and_then([&](auto) { return viewport_of(settings.viewport); }).and_then([&](CRhinoViewport& viewport) {
        return displays.settings.add([&] {
            std::shared_ptr<Settings> held{new Settings{}, values::Release_on_main_thread<Settings>{}};
            return change_settings(*held, viewport, settings).transform([&] { return std::move(held); });
        });
    });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_viewport_frame_rate_read(rhino_uuid viewport, uint32_t* frames_per_second) noexcept {
    return values::boundary(values::borrowed(frames_per_second),
        [viewport] { return values::require_main_thread().and_then([&viewport] { return viewport_of(viewport); }).and_then(pipeline_of).transform(&CRhinoDisplayPipeline::GetFramesPerSecond); });
}

}
