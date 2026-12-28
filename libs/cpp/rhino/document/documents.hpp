#pragma once

#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>

#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/slot_map.hpp"

class CRhinoDoc;
class CRhinoObject;
class ON_3dmObjectAttributes;
class ON_Geometry;

namespace rhino::document {

// --- [TYPES] ---------------------------------------------------------------------------

class Leases {
public:
    static constexpr std::uint32_t pool_count{1U};

    explicit Leases(std::uint32_t pool)
        : leases_{pool} {}

    auto save_snapshot(std::uint32_t document) -> std::expected<rhino_handle, values::Rhino_error>;
    auto restore_snapshot(rhino_handle handle) const -> std::expected<void, values::Rhino_error>;
    auto pause_history(std::uint32_t document) -> std::expected<rhino_handle, values::Rhino_error>;
    auto release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error>;

private:
    struct Lease {
        std::uint32_t document;
        std::optional<ON_UUID> snapshot;
        std::shared_ptr<const void> hold;
    };

    values::Slot_map<Lease> leases_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto document_at(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDoc>, values::Rhino_error>;
auto object_at(const rhino_object& object) -> std::expected<std::reference_wrapper<const CRhinoObject>, values::Rhino_error>;
auto object_from(const ON_Geometry& geometry, std::optional<const CRhinoObject&> original, std::optional<const ON_3dmObjectAttributes&> attributes)
    -> std::expected<std::unique_ptr<CRhinoObject>, values::Rhino_error>;

}
