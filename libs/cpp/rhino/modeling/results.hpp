#pragma once

#include <algorithm>
#include <concepts>
#include <cstddef>
#include <expected>
#include <functional>
#include <memory>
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
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PIECES]

template <std::derived_from<ON_Geometry> Piece>
auto piece_of(const ON_Geometry* _Nullable lent [[clang::lifetimebound]]) -> std::expected<std::reference_wrapper<const Piece>, values::Rhino_error> {
    return values::as<Piece>(lent).and_then([](const Piece& piece) static {
        const auto brep = data::outcomes::borrowed(ON_Brep::Cast(&piece));
        const auto mesh = data::outcomes::borrowed(ON_Mesh::Cast(&piece));
        return values::require((!brep || brep->IsValidTopology()) && (!mesh || !mesh->IsCorrupt(false, true, nullptr)), values::Rhino_error::invalid).transform([&piece] { return std::cref(piece); });
    });
}

template <std::derived_from<ON_Geometry> Geometry>
auto pieces_of(const ON_Geometry* _Nonnull const* _Nullable first [[clang::lifetimebound]], std::size_t count) -> std::expected<ON_SimpleArray<const Geometry*>, values::Rhino_error> {
    return values::elements_of(first, count)
        .and_then([](std::span<const ON_Geometry* const> lent) static { return data::outcomes::traverse(lent, piece_of<Geometry>); })
        .and_then([](const std::vector<std::reference_wrapper<const Geometry>>& held) static {
            return values::simple_array_of(held, [](std::reference_wrapper<const Geometry> piece) static { return &piece.get(); });
        });
}

}
