#pragma once

#include <cstddef>
#include <span>
#include <vector>

#include <catch2/catch_test_macros.hpp>

#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/pictures.h"

namespace test::metal {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto lowered(const field_graph& graph, std::span<std::byte> record = {}, std::span<field_picture_slot> pictures = {}) -> std::vector<std::byte> {
    const auto lower = [&](std::span<std::byte> room) {
        const field_storage storage{.record = record.data(), .bytes = room.data(), .capacity = room.size(), .pictures = pictures.data(), .picture_capacity = pictures.size()};
        const auto answer = field_graph_lower(&graph, &storage);
        REQUIRE(answer.refusal == field_refusal_none);
        return std::size_t{answer.bytes};
    };
    std::vector<std::byte> chain(lower({}));
    chain.resize(lower(chain));
    return chain;
}

}
