#pragma once

#include <concepts>
#include <optional>
#include <type_traits>

namespace data::outcomes {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Value, typename... Cases>
concept One_of = (std::same_as<std::remove_cvref_t<Value>, Cases> || ...);

template <typename... Arms>
struct Overloaded : Arms... {
    using Arms::operator()...;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Kind, typename Choice>
constexpr auto alternative(Choice& choice [[clang::lifetimebound]]) {
    return choice.template visit<std::optional<std::conditional_t<std::is_const_v<Choice>, const Kind&, Kind&>>>(
        Overloaded{[](One_of<Kind> auto& held [[clang::lifetimebound]]) static -> auto& { return held; }, [](auto&) static { return std::nullopt; }});
}

}
