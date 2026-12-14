#pragma once

#include <string>
#include <vector>

namespace rasm::bench {

// --- [MODELS] --------------------------------------------------------------------------

struct Call_site {
    std::vector<std::string> stack;
    double allocations;
    double bytes;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto call_sites(double iterations) -> std::vector<Call_site>;

}
