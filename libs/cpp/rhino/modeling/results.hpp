#pragma once

#include <algorithm>
#include <concepts>
#include <expected>
#include <memory>
#include <utility>

#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"

namespace rhino::modeling {

// --- [MODELS] --------------------------------------------------------------------------

template <std::derived_from<ON_Geometry> Geometry>
struct Geometry_output {
    ON_SimpleArray<Geometry*> items{};

    Geometry_output() = default;
    Geometry_output(const Geometry_output&) = delete;
    auto operator=(const Geometry_output&) -> Geometry_output& = delete;

    ~Geometry_output() { std::ranges::for_each(items, std::default_delete<Geometry>{}); }

    auto transfer(ON_SimpleArray<Geometry*>& output) noexcept -> std::expected<void, values::Rhino_error> {
        output = std::move(items);
        return {};
    }

    template <typename Base>
        requires std::derived_from<Geometry, Base>
    auto transfer(ON_SimpleArray<Base*>& output) -> std::expected<void, values::Rhino_error> {
        ON_SimpleArray<Base*> converted;
        return values::assign_range(converted, items).transform([&] {
            output = std::move(converted);
            items.Empty();
        });
    }
};

}
