#pragma once

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "effect.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

namespace graphics::effects {

// --- [TYPES] ---------------------------------------------------------------------------

struct Effect_kernels {
    const char* even{};
    const char* varied{};
};

struct Effect_table {
    std::uint32_t role{};
    std::size_t offset{};
};

struct Effect_look {
    Effect_kernels kernels{};
    effect_placement placement{};
    scheduling::Record record{};
    std::vector<scheduling::Handle> handles{};
    std::span<const simd_half4> colors{};
    const void* fields{};
    std::uint32_t followed{};
    scheduling::Resource beneath{};
    scheduling::Resource levels{};
    scheduling::Resource own{};
    scheduling::Reach reach{};
    float weight{1.0F};
};

struct Canvas_roles {
    std::uint32_t picture;
    std::uint32_t scene;
    std::uint32_t followed;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CHAINS]

template <typename Item>
auto read_at(std::span<const std::byte> bytes, std::size_t place) -> Item {
    Item item{};
    std::ranges::copy(bytes.subspan(place, sizeof(Item)), std::as_writable_bytes(std::span{&item, 1UZ}).begin());
    return item;
}

inline auto follower_of(std::span<const std::byte> chain, std::size_t control) -> std::optional<std::size_t> {
    struct Walk {
        std::size_t place{};
        std::optional<std::size_t> found{};
    };

    return std::ranges::fold_left(std::views::indices(read_at<field_chain_header>(chain, 0UZ).steps), Walk{.place = sizeof(field_chain_header)}, [&](const Walk& walk, std::uint32_t) {
        const auto step = read_at<field_step>(chain, walk.place);
        const auto rows = std::views::indices(std::size_t{step.followers})
                          | std::views::transform([&](std::size_t index) { return walk.place + sizeof(field_step) + ((step.own + index) * sizeof(field_follower)); });
        const auto match = std::ranges::find_if(rows, [&](std::size_t row) { return read_at<field_follower>(chain, row).offset == control; });
        return Walk{.place = walk.place + step.stride, .found = match != rows.end() ? std::optional{*match} : walk.found};
    }).found;
}

inline auto follows(const effect_canvas& canvas, std::size_t control) -> bool { return follower_of(scheduling::chain_of(canvas.fields).bytes, control).has_value(); }

// --- [RECORDS]

template <typename Effect>
auto behind(const Effect& effect, std::span<const std::byte> rows) -> scheduling::Record {
    constexpr auto alignment = sizeof(parameter_step);
    constexpr auto room = ((sizeof(Effect) + alignment - 1U) / alignment * alignment) - sizeof(Effect);
    return scheduling::Record{effect, std::vector<std::byte>(rows.empty() ? 0UZ : room), rows};
}

inline auto table(scheduling::Plan& plan, std::uint32_t role) -> scheduling::Resource { return plan.supplied(role, scheduling::standing_whole(scheduling::plane(scheduling_format_any, 0U, 0U))); }

template <typename Effect>
auto with_tables(const Effect& effect, std::span<const Effect_table> tables, const scheduling_request& request) -> Effect {
    constexpr shading_texture_table bound{.handle = 1U};
    auto held = effect;
    std::ranges::for_each(tables | std::views::filter([&](const Effect_table& each) { return scheduling::includes(request.held, each.role); }),
        [&](const Effect_table& each) { std::ranges::copy(std::as_bytes(std::span{&bound, 1UZ}), std::as_writable_bytes(std::span{&held, 1UZ}).subspan(each.offset).begin()); });
    return held;
}

inline auto tables_of(scheduling::Plan& plan, std::span<const Effect_table> tables) -> std::vector<scheduling::Handle> {
    return tables | std::views::filter([&](const Effect_table& each) { return plan.holds(each.role); }) | std::views::transform([&](const Effect_table& each) {
        return scheduling::Handle{.record = 0U, .offset = each.offset, .texture = table(plan, each.role)};
    }) | std::ranges::to<std::vector>();
}

// --- [PASSES]

inline auto draw(scheduling::Plan& plan, std::uint32_t picture, Effect_look look) -> void {
    constexpr auto images_place = 3UZ;
    const auto chain = scheduling::chain_of(look.fields);
    const bool varies = read_at<field_chain_header>(chain.bytes, 0UZ).steps > 0U;
    const auto own = look.own == scheduling::Resource::none ? 0U : 1U;
    const auto count = chain.pictures + own;
    const auto length = sizeof(effect_placement) + (count * sizeof(effect_picture_part));
    const auto start = (length + field_alignment - 1U) / field_alignment * field_alignment;
    look.placement.image = own > 0U ? count : 0U;
    look.placement.chain = varies ? static_cast<std::uint32_t>(start) : 0U;
    const std::vector parts(count, effect_picture_part{.area = {0.0F, 0.0F, 1.0F, 1.0F}, .lanes = 4U});
    const auto image = [](std::uint32_t slot, scheduling::Resource held) static { return scheduling::Handle{.record = images_place, .offset = slot * sizeof(std::uint64_t), .texture = held}; };
    auto handles = look.handles
                   | std::views::transform([](const scheduling::Handle& handle) static { return scheduling::Handle{.record = 1UZ, .offset = handle.offset, .texture = handle.texture}; })
                   | std::ranges::to<std::vector>();
    handles.append_range(std::views::indices(chain.pictures) | std::views::transform([&](std::uint32_t slot) { return image(slot, table(plan, look.followed + slot)); }));
    handles.append_range(std::views::repeat(image(chain.pictures, look.own), own));
    plan.output({.function = varies ? look.kernels.varied : look.kernels.even, .weight = look.weight},
        scheduling::as_role(picture, plan.picture(scheduling_format_any)),
        {.resources = {look.beneath, look.levels},
            .records =
                {scheduling::Record{look.placement, parts, std::vector<std::byte>(start - length), chain.bytes},
                    std::move(look.record),
                    scheduling::Record{look.colors},
                    scheduling::Record{std::vector<std::uint64_t>(count)}},
            .handles = std::move(handles),
            .reach = {look.reach, look.reach}});
}

// --- [CANVAS]

inline auto canvas_fits(const effect_canvas& canvas, const scheduling_request& request, std::uint32_t followed, std::uint32_t colors) -> std::expected<void, scheduling_refusal> {
    const auto whole = scheduling::whole_of(canvas, request);
    const auto most = double{std::numeric_limits<std::uint64_t>::digits} - followed;
    return scheduling::every(scheduling::sized(request),
        scheduling::within("canvas.origin.x", canvas.origin.x, 0.0, static_cast<double>(whole.x) - request.width),
        scheduling::within("canvas.origin.y", canvas.origin.y, 0.0, static_cast<double>(whole.y) - request.height),
        scheduling::within("canvas.color_count", canvas.color_count, colors, canvas.colors == nullptr ? 0.0 : scheduling::greatest_finite),
        scheduling::within("canvas.fields", scheduling::chain_of(canvas.fields).pictures, 0.0, most),
        scheduling::within("canvas.reach", canvas.reach, 0.0, std::numeric_limits<double>::infinity()));
}

inline auto draw_on(scheduling::Plan& plan, const effect_canvas& canvas, const scheduling_request& request, const Canvas_roles& roles, effect_backing backing, Effect_look look) -> void {
    const auto whole = scheduling::whole_of(canvas, request);
    const packed_float2 first{static_cast<float>(canvas.origin.x), static_cast<float>(canvas.origin.y)};
    look.placement = {
        .mix = 1.0F,
        .reads = 1U,
        .blending = {.white = 1.0F},
        .margin = {-first.x, -first.y, first.x + static_cast<float>(request.width) - static_cast<float>(whole.x), first.y + static_cast<float>(request.height) - static_cast<float>(whole.y)},
        .time = canvas.time,
        .shutter = canvas.shutter,
        .pixel = 1.0F,
        .encoding = canvas.encoding,
        .across = shading_texture_wrap_clamp,
        .down = shading_texture_wrap_clamp,
        .backing = backing,
        .apart = 1U
    };
    look.beneath = plan.supplied(roles.scene);
    look.colors = data::outcomes::borrowed(canvas.colors, canvas.color_count);
    look.fields = canvas.fields;
    look.followed = roles.followed;
    look.reach = std::isfinite(canvas.reach) ? scheduling::around(scheduling::texels(canvas.reach)) : scheduling::everywhere;
    draw(plan, roles.picture, std::move(look));
}

}
