// IWYU pragma: always_keep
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

namespace test::detail {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Enum>
concept Has_reflected_names = magic_enum::is_magic_enum_supported && (magic_enum::enum_count<Enum>() != 0U);

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Error>
auto format_refusal(const Error& error) -> std::string {
    return std::format("refusal({})", Catch::Detail::stringify(error));
}

}

template <typename Enum>
    requires std::is_enum_v<Enum> && (!Catch::is_range<Enum>::value || Catch::Detail::IsStreamInsertable_v<Enum>)
struct Catch::StringMaker<Enum> {
    static auto convert(const Enum value) -> std::string { return format_enum(value); }

private:
    static auto format_enum(const Enum value) -> std::string
        requires requires(Catch::ReusableStringStream& stream) { operator<<(stream.get(), value); }
    {
        return Catch::ReusableStringStream{}.operator<<(value).str();
    }

    static auto format_enum(Enum value) -> std::string {
        auto name = reflected_name(value);
        return name.empty() ? std::format("{:d}", +std::to_underlying(value)) : std::move(name);
    }

    static auto reflected_name(Enum value) -> std::string
        requires test::detail::Has_reflected_names<Enum> && magic_enum::is_flags_enum_v<Enum>
    {
        return magic_enum::enum_flags_name<Enum, std::string>(value);
    }

    static auto reflected_name(Enum value) -> std::string
        requires test::detail::Has_reflected_names<Enum>
    {
        return std::string{magic_enum::enum_name(value)};
    }

    static auto reflected_name(Enum) -> std::string { return {}; }
};

template <typename Error>
struct Catch::StringMaker<std::unexpected<Error>> {
    static auto convert(const std::unexpected<Error>& refusal) -> std::string { return test::detail::format_refusal(refusal.error()); }
};

template <typename Value, typename Error>
struct Catch::StringMaker<std::expected<Value, Error>> {
    static auto convert(const std::expected<Value, Error>& outcome) -> std::string { return outcome ? format_success(outcome) : test::detail::format_refusal(outcome.error()); }

private:
    static auto format_success(const std::expected<Value, Error>& outcome) -> std::string
        requires(!std::is_void_v<Value>)
    {
        return std::format("value({})", Catch::Detail::stringify(*outcome));
    }

    static auto format_success(const std::expected<Value, Error>&) -> std::string { return "done"; }
};
