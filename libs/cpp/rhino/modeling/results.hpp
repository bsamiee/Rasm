#pragma once

#include <algorithm>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "rhino/arguments.hpp"
#include "rhino/errors.hpp"
#include "rhino/geometry.hpp"

namespace rhino::modeling {

// --- [TYPES] ---------------------------------------------------------------------------

template <std::derived_from<ON_Geometry> Geometry>
struct Geometry_output {
    ON_SimpleArray<Geometry*> items{};

    Geometry_output() = default;
    Geometry_output(const Geometry_output&) = delete;
    auto operator=(const Geometry_output&) -> Geometry_output& = delete;

    ~Geometry_output() { std::ranges::for_each(items, std::default_delete<Geometry>{}); }

    auto take() -> std::vector<std::unique_ptr<Geometry>> {
        std::vector<std::unique_ptr<Geometry>> owned;
        owned.reserve(items.UnsignedCount());
        std::ranges::for_each(items, [&owned](Geometry*& item) { owned.emplace_back(std::exchange(item, nullptr)); });
        return owned;
    }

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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

inline auto refusal_slot(std::int32_t* _Nullable slot [[clang::lifetimebound]]) noexcept -> std::optional<std::int32_t&> {
    const auto held = data::outcomes::borrowed(slot);
    std::ranges::for_each(held, [](std::int32_t& refused) static noexcept { refused = -1; });
    return held;
}

template <typename Step>
auto naming(std::int32_t& refused [[clang::lifetimebound]], Step step) {
    return [&refused, step = std::move(step), next = std::int32_t{}](auto&& row) mutable {
        const auto at = next++;
        return std::invoke(step, std::forward<decltype(row)>(row)).transform_error([&refused, at](values::Rhino_error cause) {
            refused = at;
            return cause;
        });
    };
}

// --- [PIECES]

template <std::derived_from<ON_Geometry> Geometry>
auto pieces_of(const void* _Nonnull const* _Nullable first [[clang::lifetimebound]], std::size_t count) -> std::expected<ON_SimpleArray<const Geometry*>, values::Rhino_error> {
    return values::elements_of(first, count)
        .and_then([](std::span<const void* const> lent) static { return data::outcomes::traverse(lent, [](const void* piece) static { return values::as<Geometry>(piece); }); })
        .and_then([](const std::vector<std::reference_wrapper<const Geometry>>& held) static {
            return values::simple_array_of(held, [](std::reference_wrapper<const Geometry> piece) static { return &piece.get(); });
        });
}

}
