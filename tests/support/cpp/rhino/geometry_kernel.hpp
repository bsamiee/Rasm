#pragma once

#include <boost/scope/scope_exit.hpp>

#include <expected>

namespace test {

extern "C" [[gnu::nothrow]] auto TL_Begin() noexcept -> int;
extern "C" [[gnu::nothrow]] auto TL_End() noexcept -> int;

class Geometry_kernel {
    struct Release {
        static auto operator()() noexcept -> void {
            const auto report = TL_End() == 0 ? +[] static noexcept {} : +[] static noexcept { __builtin_verbose_trap("Rhino geometry kernel", "TL_End failed"); };
            report();
        }
    };

    Geometry_kernel() noexcept = default;

public:
    static auto open() -> std::expected<Geometry_kernel, int> {
        const int status = TL_Begin();
        return status == 0 ? std::expected<Geometry_kernel, int>{Geometry_kernel{}} : std::unexpected{status};
    }

private:
    boost::scope::scope_exit<Release> ownership_{Release{}};
};

}
