#pragma once

#include <concepts>
#include <type_traits>

namespace data::outcomes {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Value, typename... Cases>
concept One_of = (std::same_as<std::remove_cvref_t<Value>, Cases> || ...);

template <typename... Arms>
struct Overloaded : Arms... {
    using Arms::operator()...;
};

}
