#pragma once

#include <cstdint>
#include <expected>
#include <memory>

#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/slot_map.hpp"

namespace rhino::document {

// --- [TYPES] ---------------------------------------------------------------------------

class Leases {
public:
    static constexpr std::uint32_t pool_count{1U};

    explicit Leases(std::uint32_t pool)
        : leases_{pool} {}

    auto save_snapshot(std::uint32_t document) -> std::expected<rhino_handle, values::Rhino_error>;
    auto restore_snapshot(rhino_handle handle) -> std::expected<void, values::Rhino_error>;
    auto pause_history(std::uint32_t document) -> std::expected<rhino_handle, values::Rhino_error>;
    auto release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error>;

private:
    class Lease;
    values::Slot_map<std::shared_ptr<Lease>> leases_;
};

}
