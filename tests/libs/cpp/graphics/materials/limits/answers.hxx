#pragma once

#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>

#include <concepts>
#include <memory>
#include <string>
#include <string_view>

#include "graphics/materials/interface.h"
#include "graphics/materials/interface_digest.h"

namespace material {

// --- [TYPES] ---------------------------------------------------------------------------

struct Answer {
    material_status status{};
    material_refusal refusal{};
    std::string message{};
    std::string place{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto answered(std::invocable<const material_error**> auto call) -> Answer {
    const material_error* error{};
    const auto status = call(&error);
    const std::unique_ptr<const material_error, std::constant_wrapper<material_error_destroy>> held{error};
    return held != nullptr ? Answer{.status = status, .refusal = held->refusal, .message = held->message, .place = held->place} : Answer{.status = status};
}

auto finished(std::invocable<const material_error**> auto call) -> void {
    const auto answer = answered(call);
    CAPTURE(answer.place, answer.message);
    REQUIRE(answer.status == material_status_done);
}

template <typename Made, auto Destroy>
auto made_by(std::invocable<Made**, const material_error**> auto call) -> std::unique_ptr<Made, std::constant_wrapper<Destroy>> {
    Made* made{};
    finished([&](const material_error** error) { return call(&made, error); });
    return std::unique_ptr<Made, std::constant_wrapper<Destroy>>{made};
}

inline auto library() -> const material_library& {
    [[clang::no_destroy]] static const auto opened = made_by<material_library, material_library_destroy>(
        [](material_library** made, const material_error** error) static { return material_library_open(materials_interface_digest, nullptr, nullptr, 0U, nullptr, made, error); });
    return *opened;
}

inline auto design_of(std::string_view text) {
    return made_by<material_design, material_design_destroy>(
        [&](material_design** made, const material_error** error) { return material_design_read(&library(), text.data(), text.size(), made, error); });
}

}
