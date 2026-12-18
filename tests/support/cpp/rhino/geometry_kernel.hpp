#pragma once

#include <boost/scope/scope_exit.hpp>

// --- [OPERATIONS] ----------------------------------------------------------------------

auto geometry_kernel_begin() -> void __asm__("_TL_Begin");
auto geometry_kernel_end() -> void __asm__("_TL_End");

namespace test {

// --- [SERVICES] ------------------------------------------------------------------------

struct Geometry_kernel {
    boost::scope::scope_exit<decltype(&geometry_kernel_end)> ending = [] {
        geometry_kernel_begin();
        return boost::scope::scope_exit{&geometry_kernel_end};
    }();
};

}
