#pragma once

#include <algorithm>
#include <cstdint>
#include <expected>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/registrations.hpp"

namespace test {

// --- [MODELS] --------------------------------------------------------------------------

struct Placed_primitive {
    rhino::interactive::scene::Primitive primitive{.shape = rhino_place{}};
    ON_3dPoint origin{};
    std::uint32_t copies{1U};
    ON_3dVector offset{};
    double rotation{};
    bool visible{true};
    rhino_input input{};
    rhino_range secondary{};
    rhino_part_flags flags{};

    auto part(std::uint32_t index) const -> rhino_part {
        const auto place = [](const auto& point) static -> rhino_place {
            return {.x = {.constant = point.x}, .y = {.constant = point.y}, .z = {.constant = point.z}};
        };
        return {
            .frame = rhino::values::plane_record(ON_xy_plane),
            .origin = place(origin),
            .repeat_offset = place(offset),
            .shown = {.constant = visible ? 1.0 : 0.0},
            .repeat = {.constant = static_cast<double>(copies)},
            .repeat_rotation = {.constant = rotation},
            .input = input,
            .primitives = {.first = index, .count = 1U},
            .secondary = secondary,
            .negative_y = index,
            .positive_y = index,
            .group = index,
            .flags = flags
        };
    }

    auto placement(rhino_style_state state) const -> rhino::interactive::scene::Placement {
        const ON_3dVector translation = origin - ON_3dPoint::Origin;
        const ON_Xform frame = ON_Xform::TranslationTransformation(translation);
        const double shown = visible ? 1.0 : 0.0;
        return {
            .shown = shown,
            .opacity = shown,
            .frame = {.xform = frame, .sized = frame, .inverse = ON_Xform::TranslationTransformation(-translation), .origin = origin, .offset = offset, .rotation = rotation, .ahead = true},
            .copies = copies,
            .state = state,
            .previous_state = state,
            .visible = visible
        };
    }
};

struct Evaluated_list {
    std::vector<rhino_component> components{};
    std::vector<double> values{};
    std::vector<rhino::interactive::scene::Primitive_cache> built{};
    rhino_presence_flags presence{};
    double dpi{1.0};
    std::vector<rhino_rail> rails{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto evaluated_list(const CRhinoViewport& viewport, double pickbox_radius, std::span<const Placed_primitive> placed, Evaluated_list options = {})
    -> std::expected<std::shared_ptr<rhino::interactive::scene::List>, rhino::interactive::scene::Refusal> {
    const auto prepare = [&](std::uint32_t count) -> std::expected<rhino::interactive::scene::Rows, rhino::interactive::scene::Refusal> {
        const auto check_part = [&](std::uint32_t index) {
            const Placed_primitive& item = placed[index];
            const rhino_input& input = item.input;
            const auto input_refs = rhino::values::require(
                (input.kind != rhino_input_kind_choose || input.component < options.components.size()) && input.kind != rhino_input_kind_hold
                    && (input.kind != rhino_input_kind_carry || input.candidate_style == 0U) && rhino::interactive::scene::holds(0U, input.places)
                    && rhino::interactive::scene::holds(0U, input.joins),
                rhino::values::Rhino_error::out_of_range);
            return rhino::values::all(rhino::values::enumerator_of(input.kind), input_refs, rhino::values::flag_set_of(item.flags),
                rhino::values::require(item.secondary.count <= 1U, rhino::values::Rhino_error::invalid))
                .transform_error(rhino::interactive::scene::refused_in(rhino_display_pool_parts, index))
                .and_then([&] {
                    const auto ruler = rhino::interactive::scene::as<rhino_ruler>(item.primitive);
                    return rhino::values::require(!ruler || (ruler->rail < options.rails.size() && ruler->label_style == 0U), rhino::values::Rhino_error::out_of_range)
                        .transform_error(rhino::interactive::scene::refused_in(rhino_display_pool_primitives, index));
                });
        };
        return rhino::values::require(options.values.empty() || options.values.size() == options.components.size(), rhino::values::Rhino_error::invalid)
            .transform_error(rhino::interactive::scene::refused_in(rhino_display_pool_values))
            .and_then([&] {
                return rhino::values::require(options.built.empty() || options.built.size() == count, rhino::values::Rhino_error::invalid)
                    .transform_error(rhino::interactive::scene::refused_in(rhino_display_pool_primitives));
            })
            .and_then([&] { return rhino::values::each(std::views::indices(count), check_part); })
            .and_then([&] {
                rhino_style style{.pickbox_radius = pickbox_radius};
                std::ranges::for_each(style.states, [](rhino_state_style& state) static { state.opacity.constant = 1.0; });
                auto values = options.values.empty() ? std::vector<double>(options.components.size()) : std::move(options.values);
                return rhino::interactive::scene::prepare_list_parts({
                    .components = std::move(options.components),
                    .values = std::move(values),
                    .styles = {style},
                    .style_spans = {rhino::interactive::scene::Style_spans{}},
                    .rails = std::move(options.rails),
                    .primitives = placed | std::views::transform(&Placed_primitive::primitive) | std::ranges::to<std::vector>(),
                    .parts = std::views::zip_transform(&Placed_primitive::part, placed, std::views::indices(count)) | std::ranges::to<std::vector>(),
                    .scale = 1.0,
                    .presence = options.presence
                });
            });
    };
    return rhino::values::bounded_count<std::uint32_t>(placed.size())
        .transform_error(rhino::interactive::scene::refused_in(rhino_display_pool_parts))
        .and_then(prepare)
        .transform([&](rhino::interactive::scene::Rows rows) {
            auto list = std::make_shared<rhino::interactive::scene::List>(rhino::values::Registration{rhino_display_callbacks{}},
                std::weak_ptr<rhino::interactive::scene::Scene>{},
                rhino_handle{},
                std::make_shared<const rhino::interactive::scene::Rows>(std::move(rows)));
            list->values = list->rows->values | std::views::transform([](double value) static -> rhino::interactive::scene::Value {
                return {.current = value, .initial = value, .requested = value, .from = value};
            }) | std::ranges::to<std::vector>();
            list->changes.resize(placed.size());
            list->marked.resize(placed.size());
            auto& evaluation = rhino::interactive::scene::evaluation_for(*list, viewport.RuntimeSerialNumber());
            evaluation.refreshed.emplace(rhino::interactive::scene::Refresh_key{.values = {.revision = list->revision}});
            evaluation.dpi = options.dpi;
            std::ranges::transform(placed, rhino::interactive::scene::indices_of(list->rows->parts), evaluation.placements.begin(), [&](const Placed_primitive& item, std::uint32_t part) {
                return item.placement(rhino::interactive::scene::state_of(*list, part, list->interaction));
            });
            std::ranges::move(options.built, evaluation.built.begin());
            return list;
        });
}

}
