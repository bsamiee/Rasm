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
    scheduling_status status{};
    material_refusal refusal{};
    std::string message{};
    std::string place{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto answered(std::invocable<void**> auto call) -> Answer {
    void* error{};
    const auto status = call(&error);
    const std::unique_ptr<void, std::constant_wrapper<material_error_destroy>> held{error};
    const auto describe = [&](material_diagnostic detail) { return Answer{.status = status, .refusal = detail.refusal, .message = detail.message, .place = detail.place}; };
    return held ? describe(material_error_read(held.get())) : Answer{.status = status};
}

auto finished(std::invocable<void**> auto call) -> void {
    const auto answer = answered(call);
    CAPTURE(answer.place, answer.message);
    REQUIRE(answer.status == scheduling_status_done);
}

template <typename Made, auto Destroy>
auto made_by(std::invocable<Made**, void**> auto call) -> std::unique_ptr<Made, std::constant_wrapper<Destroy>> {
    Made* made{};
    finished([&](void** error) { return call(&made, error); });
    return std::unique_ptr<Made, std::constant_wrapper<Destroy>>{made};
}

inline auto library() -> const material_library& {
    [[clang::no_destroy]] static const auto opened = made_by<material_library, material_library_destroy>([](material_library** made, void** error) static {
        const auto verified = material_interface_verify(materials_interface_digest);
        return verified == scheduling_status_done ? material_library_open(nullptr, nullptr, 0U, nullptr, made, error) : verified;
    });
    return *opened;
}

inline auto design_of(std::string_view text) {
    return made_by<material_design, material_design_destroy>([&](material_design** made, void** error) { return material_design_read(&library(), text.data(), text.size(), made, error); });
}

}
