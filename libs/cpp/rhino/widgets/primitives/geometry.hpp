#pragma once

#include <concepts>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <span>
#include <variant>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "rhino/widgets/lists.h"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Refusal;

struct Geometry : std::variant<std::shared_ptr<const ON_Curve>,
                      std::shared_ptr<const ON_Hatch>,
                      std::shared_ptr<const ON_PointCloud>,
                      std::shared_ptr<const ON_Mesh>,
                      std::shared_ptr<const ON_Brep>,
                      std::shared_ptr<const ON_Surface>,
                      std::shared_ptr<const ON_SubD>,
                      std::shared_ptr<const ON_Annotation>,
                      std::shared_ptr<const ON_TextDot>,
                      std::shared_ptr<const ON_Light>,
                      std::shared_ptr<const ON_NurbsCage>> {
    template <std::derived_from<ON_Geometry> Shape>
    explicit Geometry(std::shared_ptr<const Shape> shape)
        : variant{shape}, content_{content_of(*shape)} {}

    static auto content_of(const ON_Geometry& shape) -> std::uint64_t { return (static_cast<std::uint64_t>(shape.ObjectType()) << 32U) | shape.DataCRC(0U); }

    auto content() const noexcept -> std::uint64_t { return content_; }

private:
    std::uint64_t content_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::derived_from<ON_Geometry> Derived>
auto as(const Geometry& geometry [[clang::lifetimebound]]) -> std::optional<const Derived&> {
    return geometry.visit(data::outcomes::Overloaded{
        [](const std::shared_ptr<const Derived>& held) static { return data::outcomes::borrowed(held.get()); }, [](const auto&) static { return std::optional<const Derived&>{}; }
    });
}

auto geometries_of(const rhino_display_list& list, std::span<const Geometry> prior) -> std::expected<std::vector<Geometry>, Refusal>;

}
