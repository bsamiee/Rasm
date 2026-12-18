#pragma once

#include <boost/scope/scope_exit.hpp>

#include <expected>

namespace test {

extern "C" [[gnu::nothrow]] auto TL_Begin() noexcept -> int;
extern "C" [[gnu::nothrow]] auto TL_End() noexcept -> int;

class Geometry_kernel {
    struct Release {
        static auto operator()() noexcept -> void {
            const int status = TL_End();
            status == 0 ? void() : __builtin_verbose_trap("Rhino geometry kernel", "TL_End failed");
        }
    };

    explicit Geometry_kernel(Release release) noexcept
        : ownership_{release} {}

public:
    static auto open() -> std::expected<Geometry_kernel, int> {
        const int status = TL_Begin();
        return status == 0 ? std::expected<Geometry_kernel, int>{Geometry_kernel{Release{}}} : std::unexpected{status};
    }

private:
    boost::scope::scope_exit<Release> ownership_;
};

}
