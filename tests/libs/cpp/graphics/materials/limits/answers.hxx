#pragma once

#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>

#include <concepts>
#include <memory>
#include <span>
#include <string>
#include <string_view>
#include <utility>

#include "graphics/materials/design.h"
#include "graphics/materials/interface_digest.h"
#include "graphics/materials/library.h"
#include "graphics/scheduling/queue.h"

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
    std::unique_ptr<void, std::constant_wrapper<material_error_destroy>> held;
    const auto status = call(std::out_ptr(held));
    const auto describe = [&](material_diagnostic detail) { return Answer{.status = status, .refusal = detail.refusal, .message = detail.message, .place = detail.place}; };
    return held ? describe(material_error_read(held.get())) : Answer{.status = status};
}

auto finished(std::invocable<void**> auto call) -> void {
    const auto answer = answered(std::move(call));
    CAPTURE(answer.place, answer.message);
    REQUIRE(answer.status == scheduling_status_done);
}

template <typename Made, auto Destroy, typename... Inputs>
auto made_by(std::invocable<Inputs..., Made**, void**> auto create, Inputs... inputs) -> std::unique_ptr<Made, std::constant_wrapper<Destroy>> {
    std::unique_ptr<Made, std::constant_wrapper<Destroy>> made;
    finished([&](void** error) { return create(inputs..., std::out_ptr(made), error); });
    return made;
}

inline auto library() -> const material_library& {
    [[clang::no_destroy]] static const auto opened = made_by<material_library, material_library_destroy>([](material_library** made, void** error) static {
        const auto verified = material_interface_verify(materials_interface_digest);
        return verified == scheduling_status_done ? material_library_open(nullptr, nullptr, 0U, nullptr, made, error) : verified;
    });
    return *opened;
}

inline auto design_of(std::string_view text) { return made_by<material_design, material_design_destroy>(material_design_read, &library(), text.data(), text.size()); }

inline constexpr auto compiled = [](const material_design& design, std::span<void* const> pictures = {}) static {
    return made_by<material_program, material_program_destroy>(material_design_compile, &design, pictures.data(), pictures.size(), nullptr);
};

}
