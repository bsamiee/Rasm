#pragma once

#include <catch2/catch_test_macros.hpp>

#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <span>
#include <utility>
#include <vector>

#include "graphics/vector/outlines.h"
#include "metal/drawing.hxx"

namespace test::vector {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto generated(const Outline& outline, std::invocable<const vector_paths&, void*, std::size_t> auto write, std::invocable<const vector_paths&> auto read, std::uint32_t seed = 0U) {
    const auto path = outline.path(seed);
    const auto source = outline.stated(std::span{&path, 1UZ});
    const auto size = std::invoke(write, source, nullptr, 0UZ);
    REQUIRE(size > 0U);
    std::vector<std::max_align_t> storage((size - 1U) / sizeof(std::max_align_t) + 1U);
    REQUIRE(std::invoke(write, source, storage.data(), size) == size);
    return std::invoke(std::move(read), *static_cast<const vector_paths*>(__builtin_assume_aligned(storage.data(), alignof(vector_paths))));
}

}
