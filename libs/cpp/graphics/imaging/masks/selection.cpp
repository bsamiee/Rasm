#include "selection.h"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/chain.h"
#include "graphics/shading/fields/lowering.h"
#include "selection.hpp"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array key_members{field_member{.kind = field_member_kind_field, .offset = __builtin_offsetof(imaging_key, source), .size = 0U}};

constexpr field_type key_type{
    .name = "imaging_key",
    .size = sizeof(imaging_key),
    .derived = 1U,
    .members = key_members.data(),
    .member_count = key_members.size(),
    .constant = nullptr,
    .moving = nullptr,
    .reach = nullptr,
    .made = nullptr
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const imaging_selection& selection, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto greatest = double{std::numeric_limits<float>::max()};
    constexpr auto roles = 64U;
    const auto chain = Chain::of(selection.fields);
    return within("canvas.shutter", selection.canvas.shutter, 0.0, greatest)
        .and_then([&] { return within("fields.pictures", chain.pictures, 0.0, roles - imaging_selection_role_followed); })
        .transform([&] {
            Plan plan{request, imaging_selection_role_matte};
            auto handles = chain.handles(plan, imaging_selection_role_followed, 0U, 0U);
            plan.run({.function = "imaging_selection_matte"},
                as_role(imaging_selection_role_matte, plane(scheduling_format_r16_unorm, request.width, request.height)),
                {.records = {Record{chain.bytes}, Record{selection.canvas}}, .handles = std::move(handles)});
            return plan;
        });
}

}

// --- [CHAINS]

auto Chain::of(const void* _Nullable fields) -> Chain {
    const auto stated = [fields](std::size_t length) { return scheduling::listed(static_cast<const std::byte*>(fields), length); };
    field_chain_header header{};
    std::ranges::copy(stated(sizeof(header)), std::as_writable_bytes(std::span{&header, 1UZ}).begin());
    std::vector<std::byte> bytes(std::from_range, stated(header.bytes));
    bytes.resize(std::max(bytes.size(), sizeof(header)) + header.pictures * sizeof(metal_table_texture));
    return {.bytes = std::move(bytes), .pictures = header.pictures};
}

auto Chain::handles(Plan& plan, std::uint32_t first_role, std::size_t record, std::size_t start) const -> std::vector<scheduling::Handle> {
    const auto table = start + bytes.size() - pictures * sizeof(metal_table_texture);
    return std::views::indices(pictures) | std::views::transform([&, table](std::uint32_t slot) {
        return scheduling::Handle{.record = record, .offset = table + slot * sizeof(metal_table_texture), .texture = plan.supplied(first_role + slot, plane(scheduling_format_any, 0U, 0U))};
    }) | std::ranges::to<std::vector>();
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" auto imaging_key_type(void) noexcept -> const field_type* { return &graphics::imaging::key_type; }

extern "C" auto imaging_selection_plan(const imaging_selection* selection, const scheduling_request* request, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*selection, *request); }, storage, size, refusal);
}

#pragma clang assume_nonnull end
