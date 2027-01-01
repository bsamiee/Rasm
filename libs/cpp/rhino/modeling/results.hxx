#pragma once

#include <algorithm>
#include <concepts>
#include <cstddef>
#include <expected>
#include <functional>
#include <memory>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/requirements.hxx"
#include "rhino/boundary.hxx"
#include "rhino/buffers.h"
#include "rhino/errors.hxx"
#include "rhino/geometry.hxx"

namespace rhino::modeling {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Record, auto Geometry = std::identity{}>
struct Geometry_output {
    ON_SimpleArray<Record> items{};

    Geometry_output() = default;
    Geometry_output(const Geometry_output&) = delete;
    auto operator=(const Geometry_output&) -> Geometry_output& = delete;

    ~Geometry_output() { std::ranges::for_each(items, std::default_delete<ON_Geometry>{}, Geometry); }

    template <typename Row = std::byte>
    auto send(const rhino_rows& receiver, const std::vector<Row>& rows = {}) -> std::expected<void, values::Rhino_error> {
        const auto deliver = [&](auto slots) { return values::send(receiver, std::span<const Row>{rows}, std::span{slots}); };
        return data::outcomes::Overloaded{
            [&](ON_SimpleArray<ON_Geometry*>& owned) { return deliver(std::move(owned)); },
            [&](auto& records) {
                std::vector<ON_Geometry*> pointers;
                pointers.reserve(records.UnsignedCount());
                std::ranges::for_each(records, [&pointers](auto& item) { pointers.push_back(std::exchange(item, nullptr)); }, Geometry);
                return deliver(std::move(pointers));
            }
        }(items);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::derived_from<ON_Geometry> Piece>
auto piece_of(const ON_Geometry* _Nullable lent [[clang::lifetimebound]]) -> std::expected<std::reference_wrapper<const Piece>, values::Rhino_error> {
    return values::as<Piece>(lent).and_then([](const Piece& piece) static {
        const auto brep = data::outcomes::borrowed(ON_Brep::Cast(&piece));
        const auto mesh = data::outcomes::borrowed(ON_Mesh::Cast(&piece));
        return data::outcomes::require((!brep || brep->IsValidTopology()) && (!mesh || !mesh->IsCorrupt(false, true, nullptr)), values::Rhino_error::invalid).transform([&piece] {
            return std::cref(piece);
        });
    });
}

template <std::derived_from<ON_Geometry> Geometry>
auto pieces_of(std::span<const ON_Geometry* const> lent [[clang::lifetimebound]]) -> std::expected<ON_SimpleArray<const Geometry*>, values::Rhino_error> {
    return values::simple_array_of(lent, [](const ON_Geometry* piece) static { return piece_of<Geometry>(piece).transform([](const Geometry& held) static { return &held; }); });
}

}
