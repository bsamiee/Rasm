#pragma once

#include <cstdint>
#include <expected>
#include <optional>

#include "rhino/values/errors.hpp"

namespace rhino::document {

// --- [SERVICES] ------------------------------------------------------------------------

class Snapshot_hold {
public:
    explicit Snapshot_hold(std::uint32_t serial)
        : serial_{serial} {}

    Snapshot_hold(Snapshot_hold&&) = delete("a temporary snapshot has one owner");
    auto operator=(Snapshot_hold&&) -> Snapshot_hold& = delete("a temporary snapshot has one owner");

    ~Snapshot_hold();

    auto restore() const -> std::expected<void, values::Rhino_error>;

    auto save(CRhinoDocProperties& properties) -> std::expected<void, values::Rhino_error>;

private:
    std::optional<ON_UUID> id_;
    std::uint32_t serial_;
};

}
