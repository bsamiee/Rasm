#pragma once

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
#include "rhino/values/registrations.hpp"

namespace test {

// --- [MODELS] --------------------------------------------------------------------------

struct Placed_primitive {
    rhino::interactive::scene::Primitive primitive{.shape = rhino_place{}};
    ON_3dPoint origin{};
    std::uint32_t copies{1U};
    ON_3dVector offset{};
    double rotation{};

    auto placement() const -> rhino::interactive::scene::Placement {
        const ON_Xform frame = ON_Xform::TranslationTransformation(origin - ON_3dPoint::Origin);
        return {
            .shown = 1.0,
            .opacity = 1.0,
            .frame = {.xform = frame, .sized = frame, .inverse = frame.Inverse(), .origin = origin, .offset = offset, .rotation = rotation, .ahead = true},
            .copies = copies,
            .state = rhino_style_state_idle,
            .visible = true
        };
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto evaluated_list(const CRhinoViewport& viewport, double pickbox_radius, std::span<const Placed_primitive> placed)
    -> std::expected<std::shared_ptr<rhino::interactive::scene::List>, rhino::interactive::scene::Refusal> {
    const auto count = static_cast<std::uint32_t>(placed.size());
    rhino::interactive::scene::Rows rows{};
    rows.styles.resize(1U);
    rows.styles.front().pickbox_radius = pickbox_radius;
    rows.rails.resize(1U);
    rows.scale = 1.0;
    rows.primitives = placed | std::views::transform(&Placed_primitive::primitive) | std::ranges::to<std::vector>();
    rows.parts = std::views::indices(count) | std::views::transform([](std::uint32_t part) static {
        rhino_part row{};
        row.primitives = {.first = part, .count = 1U};
        row.group = part;
        row.frame_kind = rhino_frame_kind_model;
        return row;
    }) | std::ranges::to<std::vector>();
    return rhino::interactive::scene::prepare_list_parts(std::move(rows)).transform([&](rhino::interactive::scene::Rows prepared) {
        auto list = std::make_shared<rhino::interactive::scene::List>(rhino::values::Registration{rhino_display_callbacks{}},
            std::weak_ptr<rhino::interactive::scene::Scene>{},
            rhino_handle{},
            std::make_shared<const rhino::interactive::scene::Rows>(std::move(prepared)));
        list->marked.resize(count);
        rhino::interactive::scene::Evaluation& evaluation = list->evaluations.emplace_back();
        evaluation.refreshed.emplace();
        evaluation.dpi = 1.0;
        evaluation.viewport = viewport.RuntimeSerialNumber();
        evaluation.placements = placed | std::views::transform(&Placed_primitive::placement) | std::ranges::to<std::vector>();
        evaluation.built.resize(count);
        return list;
    });
}

}
