#pragma once

#include <catch2/catch_tostring.hpp>
#include <magic_enum/magic_enum.hpp>

#include <concepts>
#include <expected>
#include <format>
#include <functional>
#include <string>
#include <utility>

#include "metal/bridge.h"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"

// --- [MODELS] --------------------------------------------------------------------------

template <>
struct Catch::StringMaker<rasm_rhino_handle> {
    static auto convert(rasm_rhino_handle handle) -> std::string { return std::format("handle {}:{}:{}", handle.index, handle.generation, handle.pool); }
};

template <typename Status>
    requires(std::same_as<Status, rasm::rhino::Refusal> || std::same_as<Status, rasm_rhino_status> || std::same_as<Status, rasm_metal_status>)
struct Catch::StringMaker<Status> {
    static auto convert(Status status) -> std::string {
        const auto name = magic_enum::enum_name(status);
        return name.empty() ? std::format("unknown ({})", std::to_underlying(status)) : std::string{name};
    }
};

template <typename Value>
struct Catch::StringMaker<std::reference_wrapper<Value>> {
    static auto convert(std::reference_wrapper<Value> held) -> std::string { return Catch::Detail::stringify(held.get()); }
};

template <typename Error>
struct Catch::StringMaker<std::unexpected<Error>> {
    static auto convert(const std::unexpected<Error>& refusal) -> std::string { return std::format("refusal {}", Catch::Detail::stringify(refusal.error())); }
};

template <typename Value, typename Error>
struct Catch::StringMaker<std::expected<Value, Error>> {
    static auto convert(const std::expected<Value, Error>& outcome) -> std::string {
        return outcome ? std::format("value {}", Catch::Detail::stringify(*outcome)) : Catch::Detail::stringify(std::unexpected{std::cref(outcome.error())});
    }
};

template <typename Error>
struct Catch::StringMaker<std::expected<void, Error>> {
    static auto convert(const std::expected<void, Error>& outcome) -> std::string { return outcome ? std::string{"done"} : Catch::Detail::stringify(std::unexpected{std::cref(outcome.error())}); }
};
