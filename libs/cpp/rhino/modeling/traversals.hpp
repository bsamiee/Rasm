#pragma once

#include <concepts>
#include <expected>
#include <functional>
#include <type_traits>

namespace rhino::modeling {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Result, typename Step>
    requires std::same_as<Result, std::invoke_result_t<const Step&, typename Result::value_type::value_type>>
auto converge(Result pending, const Step& step) -> std::expected<void, typename Result::error_type> {
    while (pending && *pending) {
        pending = std::invoke(step, **pending);
    }
    return pending.transform([](const auto&) static noexcept {});
}

}
