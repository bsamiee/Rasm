#include "rhino/viewport/pipelines/settings.h"

#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"
#include "rhino/viewport/state.hpp"

namespace rhino::viewport {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Field {
    rasm_rhino_viewport_flags flag;
    auto (*apply)(CRhinoViewport& viewport, const rasm_rhino_viewport_settings& settings, Settings& held) -> std::expected<void, values::Rhino_error>;
    auto (*restore)(CRhinoViewport& viewport, const Settings& held) -> void;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIELDS]

auto pipeline_of(const CRhinoViewport& viewport) -> std::expected<std::reference_wrapper<CRhinoDisplayPipeline>, values::Rhino_error> {
    return values::present(viewport.DisplayPipeline(), values::Rhino_error::missing);
}

auto engine_of(const CRhinoViewport& viewport) -> std::expected<std::reference_wrapper<CRhinoDisplayEngine>, values::Rhino_error> {
    return pipeline_of(viewport).and_then([](const CRhinoDisplayPipeline& pipeline) static { return values::present(pipeline.Engine(), values::Rhino_error::declined); });
}

constexpr std::array fields{
    Field{
        .flag = rasm_rhino_viewport_flags_objects,
        .apply =
            [](CRhinoViewport& viewport, const rasm_rhino_viewport_settings& settings, Settings&) static {
                return values::build_from([](CRhinoDisplayPipeline& pipeline, const ObjectArray& listed) static { pipeline.SetCustomDrawList(listed); },
                    pipeline_of(viewport),
                    values::elements_of(settings.objects, settings.object_count)
                        .and_then([](std::span<const rasm_rhino_object> stated) static { return values::traverse(stated, values::object_of); })
                        .and_then([](const std::vector<std::reference_wrapper<const CRhinoObject>>& found) static {
                            return values::simple_array_of(found, [](const CRhinoObject& object) static { return &object; });
                        }));
            },
        .restore =
            [](CRhinoViewport& viewport, const Settings&) static {
                std::ranges::for_each(values::borrowed(viewport.DisplayPipeline()), [](CRhinoDisplayPipeline& pipeline) static { pipeline.SetCustomDrawList(ObjectArray{}); });
            }
    },
    Field{
        .flag = rasm_rhino_viewport_flags_level_of_detail,
        .apply =
            [](CRhinoViewport& viewport, const rasm_rhino_viewport_settings& settings, Settings&) static {
                return pipeline_of(viewport).and_then(
                    [&settings](CRhinoDisplayPipeline& pipeline) { return values::require(pipeline.SetLevelOfDetail(settings.level_of_detail), values::Rhino_error::declined); });
            },
        .restore = [](CRhinoViewport& viewport,
                       const Settings&) static { std::ranges::for_each(values::borrowed(viewport.DisplayPipeline()), [](CRhinoDisplayPipeline& pipeline) static { pipeline.ResetLevelOfDetail(); }); }
    },
    Field{
        .flag = rasm_rhino_viewport_flags_samples,
        .apply =
            [](CRhinoViewport& viewport, const rasm_rhino_viewport_settings& settings, Settings& held) static {
                return engine_of(viewport).and_then([&](CRhinoDisplayEngine& engine) {
                    held.samples = engine.GetMultiSampleMode();
                    return values::require(engine.SetMultiSampleMode(settings.samples), values::Rhino_error::declined);
                });
            },
        .restore =
            [](CRhinoViewport& viewport, const Settings& held) static {
                std::ranges::for_each(values::borrowed(viewport.DisplayPipeline()).and_then([](const CRhinoDisplayPipeline& pipeline) static { return values::borrowed(pipeline.Engine()); }),
                    [&held](CRhinoDisplayEngine& engine) { engine.SetMultiSampleMode(held.samples); });
            }
    },
    Field{
        .flag = rasm_rhino_viewport_flags_model_pose,
        .apply =
            [](CRhinoViewport& viewport, const rasm_rhino_viewport_settings& settings, Settings& held) static {
                return values::check(std::bit_cast<ON_Xform>(settings.model_pose)).transform([&](const ON_Xform& pose) {
                    viewport.GetModelXform(held.model_pose);
                    viewport.SetModelXform(pose);
                });
            },
        .restore = [](CRhinoViewport& viewport, const Settings& held) static { viewport.SetModelXform(held.model_pose); }
    },
    Field{
        .flag = rasm_rhino_viewport_flags_marked_pose,
        .apply =
            [](CRhinoViewport& viewport, const rasm_rhino_viewport_settings& settings, Settings& held) static {
                return values::check(std::bit_cast<ON_Xform>(settings.marked_pose)).transform([&](const ON_Xform& pose) {
                    viewport.GetMarkedObjectXform(&held.mark, held.marked_pose);
                    viewport.SetMarkedObjectXform(settings.mark, pose);
                });
            },
        .restore = [](CRhinoViewport& viewport, const Settings& held) static { viewport.SetMarkedObjectXform(held.mark, held.marked_pose); }
    }
};

}

// --- [SETTINGS]

Settings::~Settings() {
    values::contain([this] {
        std::ranges::for_each(values::borrowed(CRhinoViewport::FromViewportId(viewport)), [this](CRhinoViewport& shown) {
            std::ranges::for_each(
                fields | std::views::filter([this](const Field& field) { return magic_enum::enum_flags_test(applied, field.flag); }), [&](const Field& field) { field.restore(shown, *this); });
        });
    });
}

auto apply_settings(State& state, const rasm_rhino_viewport_settings& settings) -> std::expected<rasm_rhino_handle, values::Rhino_error> {
    using magic_enum::bitwise_operators::operator|;
    return values::build_from(
        [&](rasm_rhino_viewport_flags flags, CRhinoViewport& viewport) {
            auto held = std::make_unique<Settings>(viewport.ViewportId());
            return values::each(fields | std::views::filter([flags](const Field& field) { return magic_enum::enum_flags_test(flags, field.flag); }), [&](const Field& field) {
                return field.apply(viewport, settings, *held).transform([&] { held->applied = held->applied | field.flag; });
            }).and_then([&] { return state.settings.add([&held](rasm_rhino_handle) { return std::move(held); }); });
        },
        values::flag_set_of(settings.flags),
        values::present(CRhinoViewport::FromViewportId(std::bit_cast<ON_UUID>(settings.viewport)), values::Rhino_error::missing));
}

}
