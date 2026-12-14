#pragma once

#include <cstddef>
#include <functional>
#include <iterator>
#include <optional>
#include <ranges>

#include "rhino/core/decoding.hpp"

namespace rasm::rhino::document {

// --- [MODELS] --------------------------------------------------------------------------

class Object_cursor {
public:
    using difference_type = std::ptrdiff_t;
    using value_type = CRhinoObject;

    explicit Object_cursor(CRhinoObjectIterator& source [[clang::lifetimebound]])
        : source_{source}, current_{borrowed(source.First())} {}

    auto operator*() const noexcept -> const CRhinoObject& { return *current_; }

    auto operator++() -> Object_cursor& {
        (*this)++;
        return *this;
    }

    auto operator++(int) -> void { current_ = borrowed(source_.get().Next()); }

    friend auto operator==(const Object_cursor& cursor, std::default_sentinel_t) noexcept -> bool { return !cursor.current_; }

private:
    std::reference_wrapper<CRhinoObjectIterator> source_;
    std::optional<CRhinoObject&> current_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto objects_in(CRhinoObjectIterator& source [[clang::lifetimebound]]) -> std::ranges::subrange<Object_cursor, std::default_sentinel_t> {
    return {Object_cursor{source}, std::default_sentinel};
}

}
