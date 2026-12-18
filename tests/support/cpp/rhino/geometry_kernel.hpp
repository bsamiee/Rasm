#pragma once

#include <boost/scope/scope_exit.hpp>

#include <cstddef>
#include <format>
#include <mutex>
#include <stdexcept>

namespace test {

extern "C" auto TL_Begin() -> int;
extern "C" auto TL_End() -> int;

class [[nodiscard]] Geometry_kernel {
public:
    Geometry_kernel() = default;

private:
    static inline constinit std::mutex lifecycle_;
    static inline constinit std::size_t owners_{};

    struct Release {
        static auto operator()() noexcept -> void {
            const std::lock_guard lock{lifecycle_};
            if (--owners_ == 0 && TL_End() != 0) {
                __builtin_verbose_trap("Rhino geometry kernel", "TL_End failed");
            }
        }
    };

    boost::scope::scope_exit<Release> ownership_ = [] static {
        const std::lock_guard lock{lifecycle_};
        const auto status = owners_ == 0 ? TL_Begin() : 0;
        owners_ = status == 0 ? owners_ + 1 : throw std::runtime_error{std::format("TL_Begin returned {}", status)};
        return boost::scope::scope_exit{Release{}};
    }();
};

}
