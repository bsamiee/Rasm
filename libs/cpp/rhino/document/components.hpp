#pragma once

#include <concepts>
#include <expected>
#include <functional>

#include "rhino/arguments.hpp"
#include "rhino/errors.hpp"

namespace rhino::document {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::derived_from<ON_Object> Derived>
auto as_mutable(void* _Nullable lent [[clang::lifetimebound]]) -> std::expected<std::reference_wrapper<Derived>, values::Rhino_error> {
    return values::present(static_cast<ON_Object*>(lent), values::Rhino_error::invalid).and_then([](ON_Object& object) static {
        return values::present(Derived::Cast(&object), values::Rhino_error::mismatched);
    });
}

}
