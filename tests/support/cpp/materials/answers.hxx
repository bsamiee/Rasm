#pragma once

#include <concepts>
#include <cstddef>
#include <memory>
#include <span>
#include <string>
#include <utility>

#include "data/outcomes/borrowed.hxx"
#include "graphics/materials/interface_digest.h"
#include "graphics/materials/library.h"
#include "graphics/scheduling/queue.h"

namespace test::material {

// --- [TYPES] ---------------------------------------------------------------------------

struct Answer {
    scheduling_status status{};
    material_refusal refusal{};
    std::string message{};
    std::string place{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename... Inputs>
auto answer(std::invocable<Inputs..., void**> auto call, Inputs&&... inputs) -> Answer {
    std::unique_ptr<void, std::constant_wrapper<material_error_destroy>> held;
    const auto status = call(std::forward<Inputs>(inputs)..., std::out_ptr(held));
    const auto describe = [&](material_diagnostic detail) { return Answer{.status = status, .refusal = detail.refusal, .message = detail.message, .place = detail.place}; };
    return held ? describe(material_error_read(held.get())) : Answer{.status = status};
}

inline constexpr auto open_library = [](auto queue, std::span<const material_source> shaders, material_library** made, void** error) static {
    const auto status = material_interface_verify(materials_interface_digest);
    return status == scheduling_status_done ? material_library_open(queue, shaders.data(), shaders.size(), nullptr, made, error) : status;
};

template <typename Item>
auto listed(const material_library& library [[clang::lifetimebound]], std::size_t (*read)(const material_library*, const Item**)) -> std::span<const Item> {
    const Item* first{};
    const auto count = read(&library, &first);
    return data::outcomes::borrowed(first, count);
}

}
