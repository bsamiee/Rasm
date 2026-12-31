#pragma once

#include <concepts>
#include <memory>
#include <span>
#include <string_view>
#include <utility>

#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>

#include "graphics/materials/design.h"
#include "graphics/materials/library.h"
#include "graphics/scheduling/queue.h"
#include "materials/answers.hxx"

namespace material {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto finished(const test::material::Answer& answer) -> void {
    CAPTURE(answer.place, answer.message);
    REQUIRE(answer.status == scheduling_status_done);
}

template <typename Made, auto Destroy, typename... Inputs>
auto made_by(std::invocable<Inputs..., Made**, void**> auto create, Inputs&&... inputs) -> std::unique_ptr<Made, std::constant_wrapper<Destroy>> {
    std::unique_ptr<Made, std::constant_wrapper<Destroy>> made;
    finished(test::material::answer(create, std::forward<Inputs>(inputs)..., std::out_ptr(made)));
    return made;
}

inline auto library() -> const material_library& {
    [[clang::no_destroy]] static const auto opened = made_by<material_library, material_library_destroy>(test::material::open_library, nullptr, std::span<const material_source>{});
    return *opened;
}

inline auto design_of(std::string_view text) { return made_by<material_design, material_design_destroy>(material_design_read, &library(), text.data(), text.size()); }

inline constexpr auto compiled = [](const material_design& design, std::span<void* const> pictures = {}) static {
    return made_by<material_program, material_program_destroy>(material_design_compile, &design, pictures.data(), pictures.size(), nullptr);
};

}
