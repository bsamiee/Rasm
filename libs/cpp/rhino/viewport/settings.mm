#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum_bitwise.hpp>
#include <magic_enum/magic_enum_flags.hpp>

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

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Field {
    rhino_viewport_flags flag;
    auto (*apply)(CRhinoViewport& viewport, const rhino_viewport_settings& settings, Settings& held) -> std::expected<void, values::Rhino_error>;
    auto (*restore)(CRhinoViewport& viewport, const Settings& held) -> std::expected<void, values::Rhino_error>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto engine_of(const CRhinoViewport& viewport) -> std::expected<std::reference_wrapper<CRhinoDisplayEngine>, values::Rhino_error> {
    return pipeline_of(viewport).and_then([](const CRhinoDisplayPipeline& pipeline) static { return values::present(pipeline.Engine(), values::Rhino_error::declined); });
}

template <auto Write, typename Target, typename Value>
    requires std::same_as<std::invoke_result_t<decltype(Write), Target&, Value>, bool>
auto write_setting(Target& target, Value value) -> std::expected<void, values::Rhino_error> {
    return values::require(std::invoke(Write, target, value), values::Rhino_error::declined);
}

template <auto Write, typename Target, typename Value>
    requires std::same_as<std::invoke_result_t<decltype(Write), Target&, Value>, void>
auto write_setting(Target& target, Value value) -> std::expected<void, values::Rhino_error> {
    std::invoke(Write, target, value);
    return {};
}

template <auto Host, auto Read, auto Write, auto Requested, auto Saved, auto Decode = [](auto value) static { return std::expected<decltype(value), values::Rhino_error>{value}; }>
constexpr auto setting(rhino_viewport_flags flag) -> Field {
    return Field{
        .flag = flag,
        .apply =
            [](CRhinoViewport& viewport, const rhino_viewport_settings& settings, Settings& held) static {
                return Decode(settings.*Requested).and_then([&](auto value) {
                    return Host(viewport).and_then([&](auto target) {
                        held.*Saved = std::invoke(Read, target.get());
                        auto revert = boost::scope::make_scope_exit([&] noexcept { values::contain([&] { return write_setting<Write>(target.get(), held.*Saved); }); });
                        return write_setting<Write>(target.get(), value).transform([&] { revert.set_active(false); });
                    });
                });
            },
        .restore = [](CRhinoViewport& viewport, const Settings& held) static { return Host(viewport).and_then([&](auto target) { return write_setting<Write>(target.get(), held.*Saved); }); }
    };
}

constexpr std::array fields{
    Field{
        .flag = rhino_viewport_flags_objects,
        .apply =
            [](CRhinoViewport& viewport, const rhino_viewport_settings& settings, Settings&) static {
                return values::build_from([](CRhinoDisplayPipeline& pipeline, const ObjectArray& listed) static { pipeline.SetCustomDrawList(listed); },
                    pipeline_of(viewport),
                    values::elements_of(settings.objects, settings.object_count)
                        .and_then([](std::span<const rhino_object> stated) static { return values::traverse(stated, values::object_of); })
                        .and_then([](const std::vector<std::reference_wrapper<const CRhinoObject>>& found) static {
                            return values::simple_array_of(found, [](const CRhinoObject& object) static { return &object; });
                        }));
            },
        .restore = [](CRhinoViewport& viewport,
                       const Settings&) static { return pipeline_of(viewport).transform([](CRhinoDisplayPipeline& pipeline) static { pipeline.SetCustomDrawList(ObjectArray{}); }); }
    },
    Field{
        .flag = rhino_viewport_flags_level_of_detail,
        .apply =
            [](CRhinoViewport& viewport, const rhino_viewport_settings& settings, Settings& held) static {
                return pipeline_of(viewport).and_then([&](CRhinoDisplayPipeline& pipeline) {
                    held.level_of_detail = pipeline.m_nLOD;
                    return values::require(pipeline.SetLevelOfDetail(settings.level_of_detail), values::Rhino_error::declined);
                });
            },
        .restore =
            [](CRhinoViewport& viewport, const Settings& held) static {
                return pipeline_of(viewport).and_then([&held](CRhinoDisplayPipeline& pipeline) {
                    return values::require(held.level_of_detail == 0U ? pipeline.ResetLevelOfDetail() : pipeline.SetLevelOfDetail(held.level_of_detail), values::Rhino_error::declined);
                });
            }
    },
    setting<engine_of, &CRhinoDisplayEngine::GetMultiSampleMode, &CRhinoDisplayEngine::SetMultiSampleMode, &rhino_viewport_settings::samples, &Settings::samples>(rhino_viewport_flags_samples),
    Field{
        .flag = rhino_viewport_flags_model_pose,
        .apply =
            [](CRhinoViewport& viewport, const rhino_viewport_settings& settings, Settings& held) static {
                return values::check(std::bit_cast<ON_Xform>(settings.model_pose)).transform([&](const ON_Xform& pose) {
                    viewport.GetModelXform(held.model_pose);
                    viewport.SetModelXform(pose);
                });
            },
        .restore = [](CRhinoViewport& viewport, const Settings& held) static { return std::expected<void, values::Rhino_error>{}.transform([&] { viewport.SetModelXform(held.model_pose); }); }
    },
    Field{
        .flag = rhino_viewport_flags_marked_pose,
        .apply =
            [](CRhinoViewport& viewport, const rhino_viewport_settings& settings, Settings& held) static {
                return values::check(std::bit_cast<ON_Xform>(settings.marked_pose)).transform([&](const ON_Xform& pose) {
                    viewport.GetMarkedObjectXform(&held.mark, held.marked_pose);
                    viewport.SetMarkedObjectXform(settings.mark, pose);
                });
            },
        .restore = [](CRhinoViewport& viewport,
                       const Settings& held) static { return std::expected<void, values::Rhino_error>{}.transform([&] { viewport.SetMarkedObjectXform(held.mark, held.marked_pose); }); }
    },
    setting<pipeline_of, &CRhinoDisplayPipeline::m_dDesiredFrameRate, &CRhinoDisplayPipeline::SetDesiredFrameRate, &rhino_viewport_settings::frame_rate, &Settings::frame_rate, values::positive>(
        rhino_viewport_flags_frame_rate),
    setting<pipeline_of, &CRhinoDisplayPipeline::DynamicDisplayDowngradeEnabled, &CRhinoDisplayPipeline::EnableDynamicDisplayDowngrade, &rhino_viewport_settings::downgrade, &Settings::downgrade>(
        rhino_viewport_flags_downgrade)
};

}

// --- [SERVICES] ------------------------------------------------------------------------

Settings::~Settings() {
    values::contain([this] { return restore(); });
}

auto Settings::restore() noexcept -> std::expected<void, values::Rhino_error> {
    return values::pooled_catch(values::outcome_of, [this] -> std::expected<void, values::Rhino_error> {
        const auto flags = std::exchange(applied, rhino_viewport_flags_none);
        const auto revert = [this, flags](CRhinoViewport& target) {
            return std::ranges::fold_left(fields | std::views::reverse | std::views::filter([flags](const Field& field) { return magic_enum::enum_flags_test(flags, field.flag); }),
                std::expected<void, values::Rhino_error>{},
                [this, &target](std::expected<void, values::Rhino_error> result, const Field& field) {
                    const auto restored = values::pooled_catch(values::outcome_of, [&] { return field.restore(target, *this); });
                    return result.and_then([&] { return restored; });
                });
        };
        return flags == rhino_viewport_flags_none ? std::expected<void, values::Rhino_error>{}
                                                  : values::borrowed(CRhinoViewport::FromViewportId(viewport)).transform(revert).value_or(std::expected<void, values::Rhino_error>{});
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto apply_settings(Displays& displays, const rhino_viewport_settings& settings) -> std::expected<rhino_handle, values::Rhino_error> {
    using magic_enum::bitwise_operators::operator|;
    return values::build_from(
        [&](rhino_viewport_flags flags, CRhinoViewport& viewport) {
            auto held = std::make_unique<Settings>(viewport.ViewportId());
            return values::each(fields | std::views::filter([flags](const Field& field) { return magic_enum::enum_flags_test(flags, field.flag); }), [&](const Field& field) {
                return field.apply(viewport, settings, *held).transform([&] { held->applied = held->applied | field.flag; });
            }).and_then([&] { return displays.settings.add([&held](rhino_handle) { return std::move(held); }); });
        },
        values::flag_set_of(settings.flags),
        viewport_of(settings.viewport));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_viewport_frame_rate_read(rhino_uuid viewport, uint32_t* frames_per_second) noexcept {
    return values::boundary(values::borrowed(frames_per_second),
        [viewport] { return values::require_main_thread().and_then([&viewport] { return viewport_of(viewport); }).and_then(pipeline_of).transform(&CRhinoDisplayPipeline::GetFramesPerSecond); });
}

}
