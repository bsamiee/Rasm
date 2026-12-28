#pragma once

namespace data::outcomes {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename... Arms>
struct Overloaded : Arms... {
    using Arms::operator()...;
};

}
