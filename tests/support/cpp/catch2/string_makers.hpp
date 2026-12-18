#pragma once

#include <catch2/catch_tostring.hpp>
#include <catch2/internal/catch_reusable_string_stream.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <concepts>
#include <expected>
#include <format>
#include <ostream>
#include <string>
#include <type_traits>
#include <utility>

template <typename Enum>
    requires std::is_enum_v<Enum> && (!Catch::is_range<Enum>::value || Catch::Detail::IsStreamInsertable_v<Enum>)
struct Catch::StringMaker<Enum> {
    static auto convert(const Enum value) -> std::string {
        if constexpr (Catch::Detail::IsStreamInsertable_v<const Enum&> && requires(std::ostream& stream) { operator<<(stream, value); }) {
            Catch::ReusableStringStream stream;
            stream.operator<<(value);
            return stream.str();
        } else {
            auto name = reflected_name(value);
            return name.empty() ? std::format("{:d}", +std::to_underlying(value)) : std::move(name);
        }
    }

private:
    static auto reflected_name(Enum value) -> std::string {
        if constexpr (!magic_enum::is_magic_enum_supported) {
            return {};
        } else {
            const auto exact = [](Enum item) static -> magic_enum::string_view {
                if constexpr (magic_enum::enum_count<Enum, magic_enum::as_common<>>() != 0U) {
                    return magic_enum::enum_name<magic_enum::as_common<>>(item);
                } else {
                    return {};
                }
            }(value);
            if constexpr (uses_flag_names()) {
                if constexpr (magic_enum::enum_count<Enum, magic_enum::as_flags<>>() != 0U) {
                    return exact.empty() ? magic_enum::enum_flags_name<Enum, std::string>(value) : std::string{exact};
                }
            }
            return std::string{exact};
        }
    }

    static consteval auto uses_flag_names() -> bool {
        if constexpr (requires { magic_enum::customize::enum_range<Enum>::is_flags; }) {
            return magic_enum::customize::enum_range<Enum>::is_flags;
        }
#if !defined(MAGIC_ENUM_NO_AUTO_IS_FLAGS)
        else if constexpr (requires {
                               { operator&(Enum{}, Enum{}) } -> std::same_as<Enum>;
                           }) {
            return requires {
                { operator|(Enum{}, Enum{}) } -> std::same_as<Enum>;
            };
        }
#endif
        else {
            return false;
        }
    }
};

namespace test::detail {

template <typename Error>
auto format_refusal(const Error& error) -> std::string {
    return std::format("refusal({})", Catch::Detail::stringify(error));
}

}

template <typename Error>
struct Catch::StringMaker<std::unexpected<Error>> {
    static auto convert(const std::unexpected<Error>& refusal) -> std::string { return test::detail::format_refusal(refusal.error()); }
};

template <typename Value, typename Error>
struct Catch::StringMaker<std::expected<Value, Error>> {
    static auto convert(const std::expected<Value, Error>& outcome) -> std::string {
        const auto accepted = [](const std::expected<Value, Error>& held) static -> std::string {
            if constexpr (std::is_void_v<Value>) {
                return "done";
            } else {
                return std::format("value({})", Catch::Detail::stringify(*held));
            }
        };
        return outcome ? accepted(outcome) : test::detail::format_refusal(outcome.error());
    }
};
