#pragma once

#include <cstddef>
#include <cstdint>
#include <iterator>
#include <ranges>

namespace rhino::document {

// --- [MODELS] --------------------------------------------------------------------------

class User_data_cursor {
public:
    using difference_type = std::ptrdiff_t;
    using value_type = ON_UserData;

    User_data_cursor() noexcept = default;

    explicit User_data_cursor(const ON_Object& object [[clang::lifetimebound]]) noexcept
        : current_{object.FirstUserData()} {}

    auto operator*() const noexcept -> const ON_UserData& { return *current_; }

    auto operator++() noexcept -> User_data_cursor& {
        current_ = current_->Next();
        return *this;
    }

    auto operator++(int) noexcept -> User_data_cursor {
        const User_data_cursor prior{*this};
        ++*this;
        return prior;
    }

    friend auto operator==(const User_data_cursor&, const User_data_cursor&) noexcept -> bool = default;
    friend auto operator==(const User_data_cursor& cursor, std::default_sentinel_t) noexcept -> bool { return cursor.current_ == nullptr; }

private:
    const ON_UserData* _Nullable current_{nullptr};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto user_data_of(const ON_Object& object [[clang::lifetimebound]]) noexcept -> std::ranges::subrange<User_data_cursor, std::default_sentinel_t> {
    return {User_data_cursor{object}, std::default_sentinel};
}

auto attributes_crc(const ON_3dmObjectAttributes& attributes, std::uint32_t seed) -> std::uint32_t;

}
