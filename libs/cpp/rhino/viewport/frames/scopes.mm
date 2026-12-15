#include "rhino/viewport/frames/scopes.h"

#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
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

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/viewport/frames/scopes.hpp"

// --- [MODELS] --------------------------------------------------------------------------

struct rasm_rhino_prior_frame {
    std::reference_wrapper<CRhinoDisplayPipeline> pipeline;
    std::optional<CDisplayPipelineAttributes> attributes;
    rhino::viewport::Pushed pushed;
};

namespace rhino::viewport {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto lights_of(const CRhinoDisplayEngine& engine) -> std::vector<ON_Light> {
    const int count = engine.LightCount();
    std::vector<ON_Light> lights;
    lights.reserve(static_cast<std::size_t>(count));
    lights.append_range(std::views::indices(count) | std::views::transform([&engine](int index) { return values::borrowed(engine.GetLight(index)); }) | std::views::join);
    return lights;
}

auto replace_lights(CRhinoDisplayEngine& engine, const std::ranges::input_range auto& lights) -> void {
    engine.ClearLights();
    std::ranges::for_each(lights, [&engine](const ON_Light& light) { engine.AddLight(light); });
}

template <std::invocable Action>
auto apply_when(bool active, Action action) noexcept -> std::expected<void, values::Rhino_error> {
    return active ? values::unpooled_catch(values::outcome_of, std::move(action)) : std::expected<void, values::Rhino_error>{};
}

}

auto light_list_of(const ON_SimpleArray<ON_Geometry*>& geometry) -> std::expected<std::vector<std::reference_wrapper<const ON_Light>>, values::Rhino_error> {
    return values::traverse(geometry, [](const ON_Geometry* element) static { return values::as<ON_Light>(element); });
}

auto push(CRhinoDisplayPipeline& pipeline, const Frame_change& change) -> std::expected<Pushed, values::Rhino_error> {
    const bool saves_depth = change.depth == Depth_buffer::clear_and_restore;
    return values::present(pipeline.Engine(), values::Rhino_error::declined).and_then([&](CRhinoDisplayEngine& engine) {
        Pushed pushed{};
        return values::unpooled_catch(values::outcome_of, [&] {
            return values::require(!saves_depth || pipeline.CanSaveDepthBuffer(), values::Rhino_error::unsupported)
                .and_then([&] {
                    pushed.back_buffer = change.saves_back_buffer && pipeline.SaveBackBuffer();
                    return values::require(pushed.back_buffer == change.saves_back_buffer, values::Rhino_error::unsupported);
                })
                .and_then([&] {
                    pushed.depth = saves_depth && pipeline.SaveDepthBuffer();
                    return values::require(pushed.depth == saves_depth, values::Rhino_error::unsupported);
                })
                .and_then([&] {
                    std::ranges::for_each(change.projection, [&](const ON_Viewport& viewport) {
                        pipeline.PushProjection(viewport);
                        pushed.projection = true;
                    });
                    std::ranges::for_each(change.lights, [&](auto lights) {
                        pushed.lights = lights_of(engine);
                        replace_lights(engine, lights);
                    });
                    std::ranges::for_each(change.writes_color, [&](bool writes) {
                        engine.PushColorWriting(writes);
                        pushed.color_write = true;
                    });
                    return apply_when(change.depth != Depth_buffer::unchanged, [&] { return std::expected<void, values::Rhino_error>{}.transform([&] { engine.ClearDepthBuffer(); }); });
                });
        }).or_else([&](values::Rhino_error reason) {
              return restore(pipeline, pushed).and_then([reason] -> std::expected<void, values::Rhino_error> { return std::unexpected{reason}; });
          }).transform([&pushed] { return std::move(pushed); });
    });
}

auto restore(CRhinoDisplayPipeline& pipeline, const Pushed& pushed) noexcept -> std::expected<void, values::Rhino_error> {
    return values::each(
        std::array{
            apply_when(
                pushed.color_write, [&] { return values::present(pipeline.Engine(), values::Rhino_error::declined).transform([](CRhinoDisplayEngine& held) static { held.PopColorWriting(); }); }),
            apply_when(pushed.lights.has_value(),
                [&] { return values::present(pipeline.Engine(), values::Rhino_error::declined).transform([&](CRhinoDisplayEngine& held) { replace_lights(held, *pushed.lights); }); }),
            apply_when(pushed.projection, [&] { return std::expected<void, values::Rhino_error>{}.transform([&] { pipeline.PopProjection(); }); }),
            apply_when(pushed.depth, [&] { return values::require(pipeline.RestoreDepthBuffer(), values::Rhino_error::declined); }),
            apply_when(pushed.back_buffer, [&] { return values::require(pipeline.RestoreBackBuffer(), values::Rhino_error::declined); })
        },
        std::identity{});
}

namespace {

auto push_frame(CRhinoDisplayPipeline& target, std::optional<const ON_Viewport&> projection, std::optional<const ON_SimpleArray<ON_Geometry*>&> lights, rasm_rhino_frame_push_flags flags)
    -> std::expected<std::unique_ptr<rasm_rhino_prior_frame>, values::Rhino_error> {
    const auto attributes = values::borrowed(std::as_const(target.m_pDisplayAttrs));
    return values::build_from(
        [&target, projection, attributes](rasm_rhino_frame_push_flags held,
            const std::optional<std::vector<std::reference_wrapper<const ON_Light>>>& listed) -> std::expected<std::unique_ptr<rasm_rhino_prior_frame>, values::Rhino_error> {
            const auto set = [held](rasm_rhino_frame_push_flags flag) { return magic_enum::enum_flags_test(held, flag); };
            const bool saves = set(rasm_rhino_frame_push_flags_saves_attributes);
            const bool clears = set(rasm_rhino_frame_push_flags_clears_depth);
            const bool discards = set(rasm_rhino_frame_push_flags_clears_depth_in_place);
            return values::require(!clears || !discards, values::Rhino_error::invalid).and_then([&] { return values::require(!saves || attributes, values::Rhino_error::declined); }).and_then([&] {
                auto owned = std::make_unique<rasm_rhino_prior_frame>(target, saves ? std::optional{*attributes} : std::nullopt, Pushed{});
                return push(target,
                    {.projection = projection,
                        .lights = listed.transform([](const auto& list) static { return std::span{list}; }),
                        .depth = clears     ? Depth_buffer::clear_and_restore
                                 : discards ? Depth_buffer::clear_in_place
                                            : Depth_buffer::unchanged,
                        .saves_back_buffer = set(rasm_rhino_frame_push_flags_saves_back_buffer),
                        .writes_color = set(rasm_rhino_frame_push_flags_disables_color_write) ? std::optional{false} : std::nullopt})
                    .transform([&owned](Pushed pushed) noexcept {
                        owned->pushed = std::move(pushed);
                        return std::move(owned);
                    });
            });
        },
        values::flag_set_of(flags),
        values::decode_optional(lights, light_list_of));
}

auto pop_frame(std::unique_ptr<rasm_rhino_prior_frame> frame) noexcept -> std::expected<void, values::Rhino_error> {
    CRhinoDisplayPipeline& pipeline = frame->pipeline.get();
    const auto attributes = apply_when(frame->attributes.has_value(),
        [&] { return values::present(pipeline.m_pDisplayAttrs, values::Rhino_error::declined).transform([&](CDisplayPipelineAttributes& target) { target = *frame->attributes; }); });
    const auto state = restore(pipeline, frame->pushed);
    return attributes ? state : attributes;
}

auto draw_nested(CRhinoDisplayPipeline& pipeline, std::optional<const CDisplayPipelineAttributes&> attributes, CSupportChannels channels, int level, bool active)
    -> std::expected<void, values::Rhino_error> {
    auto stated = attributes.transform([](const CDisplayPipelineAttributes& held) static { return CDisplayPipelineAttributes{held}; });
    return values::present(stated ? &*stated : pipeline.m_pDisplayAttrs, values::Rhino_error::declined).and_then([&](CDisplayPipelineAttributes& used) {
        return values::require(pipeline.DrawNestedFrame(&used, pipeline.m_pChannelAttrs, channels, level, active), values::Rhino_error::declined);
    });
}

auto draw_captured(CRhinoDisplayPipeline& pipeline, const ON_Viewport& destination) -> std::expected<void, values::Rhino_error> {
    return values::present(pipeline.Engine(), values::Rhino_error::declined).and_then([&](CRhinoDisplayEngine& engine) {
        return values::require(engine.CaptureFrame(pipeline.VP()) && engine.DrawCapturedFrame(destination), values::Rhino_error::unsupported);
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_frame_push(void* pipeline, const rasm_rhino_frame_scope* scope, rasm_rhino_prior_frame* _Nullable* _Nonnull prior) noexcept {
    return values::boundary(
        values::borrowed(prior),
        [](CRhinoDisplayPipeline& target, const rasm_rhino_frame_scope& stated) {
            const auto no_prior = [] static { return std::unique_ptr<rasm_rhino_prior_frame>{}; };
            return values::visit_enumerator(stated.kind,
                values::Overloaded{
                    [&](magic_enum::enum_constant<rasm_rhino_frame_scope_kind_projection>) {
                        return push_frame(target,
                            values::borrowed(static_cast<const ON_Viewport*>(stated.data.projection.projection)),
                            values::borrowed(static_cast<const ON_SimpleArray<ON_Geometry*>*>(stated.data.projection.lights)),
                            stated.data.projection.flags);
                    },
                    [&](magic_enum::enum_constant<rasm_rhino_frame_scope_kind_nested>) {
                        return draw_nested(target,
                            values::borrowed(static_cast<const CDisplayPipelineAttributes*>(stated.data.nested.attributes)),
                            CSupportChannels{stated.data.nested.channels},
                            stated.data.nested.level,
                            stated.data.nested.active)
                            .transform(no_prior);
                    },
                    [&](magic_enum::enum_constant<rasm_rhino_frame_scope_kind_captured>) {
                        return values::present(static_cast<const ON_Viewport*>(stated.data.captured), values::Rhino_error::invalid)
                            .and_then([&target](const ON_Viewport& destination) { return draw_captured(target, destination); })
                            .transform(no_prior);
                    }
                });
        },
        values::borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)),
        values::borrowed(scope));
}

extern "C" rasm_rhino_status rasm_rhino_frame_pop(void* pipeline, rasm_rhino_prior_frame* _Nullable prior) noexcept {
    return values::boundary([pipeline, prior] {
        return values::borrowed(prior)
            .transform([pipeline](rasm_rhino_prior_frame& saved) {
                return values::require(&saved.pipeline.get() == pipeline, values::Rhino_error::mismatched).and_then([&saved] { return pop_frame(std::unique_ptr<rasm_rhino_prior_frame>{&saved}); });
            })
            .value_or(std::expected<void, values::Rhino_error>{});
    });
}

}
