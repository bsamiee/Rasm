#pragma once

#include <boost/scope/scope_exit.hpp>

#include <expected>
#include <utility>

namespace test {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto claim_rhino() -> bool;

// --- [TYPES] ---------------------------------------------------------------------------

class Geometry_kernel {
    Geometry_kernel() noexcept = default;

    static auto release() noexcept -> void;
    boost::scope::scope_exit<std::constant_wrapper<release>> ownership_{std::cw<release>};

public:
    static auto open() -> std::expected<Geometry_kernel, int>;
};

}
