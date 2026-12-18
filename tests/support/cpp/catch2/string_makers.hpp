#pragma once

#include <catch2/catch_tostring.hpp>
#include <catch2/internal/catch_reusable_string_stream.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <expected>
#include <format>
#include <string>
#include <type_traits>
#include <utility>

template <typename Enum>
    requires std::is_enum_v<Enum> && (!Catch::is_range<Enum>::value || Catch::Detail::IsStreamInsertable_v<Enum>)
struct Catch::StringMaker<Enum> {
    static auto convert(const Enum value) -> std::string {
        if constexpr (requires(Catch::ReusableStringStream& stream) { operator<<(stream.get(), value); }) {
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
        } else if constexpr (magic_enum::enum_count<Enum>() == 0U) {
            return {};
        } else if constexpr (magic_enum::is_flags_enum_v<Enum>) {
            return magic_enum::enum_flags_name<Enum, std::string>(value);
        } else {
            return std::string{magic_enum::enum_name(value)};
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
