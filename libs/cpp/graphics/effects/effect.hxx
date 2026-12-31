#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <initializer_list>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#include "effect.h"

namespace graphics::effects {

// --- [TYPES] ---------------------------------------------------------------------------

struct Effect_table {
    std::uint32_t role{};
    std::size_t offset{};
};

struct Effect_look {
    const char* function{};
    effect_placement placement{};
    scheduling::Record record{};
    std::vector<scheduling::Handle> handles{};
    std::span<const simd_half4> colors{};
    std::uint32_t followed{};
    scheduling::Resource beneath{};
    scheduling::Resource levels{};
    scheduling::Resource own{};
    scheduling::Reach reach{};
    float weight{1.0F};
};

template <std::uint32_t Picture, std::uint32_t Scene, std::uint32_t Followed>
struct Canvas {
    effect_canvas canvas{};
    scheduling_request request{};
    shading_kernel_origin whole = scheduling::whole_of(canvas, request);
    scheduling::Field_view chain = scheduling::fields_of(canvas.fields);

    scheduling::Plan plan{request, Picture};
    scheduling::Resource beneath = plan.supplied(Scene);
    std::vector<scheduling::Handle> handles{};

    auto extent() const -> packed_float2 { return {static_cast<float>(whole.x), static_cast<float>(whole.y)}; }

    auto follows(std::size_t control) const -> bool;

    auto fits(std::size_t colors) const -> std::expected<void, scheduling_refusal> {
        return scheduling::every(scheduling::sized(request),
            scheduling::within("canvas.origin.x", canvas.origin.x, 0.0, static_cast<double>(whole.x) - request.width),
            scheduling::within("canvas.origin.y", canvas.origin.y, 0.0, static_cast<double>(whole.y) - request.height),
            scheduling::within("canvas.color_count", canvas.color_count, colors, canvas.colors == nullptr ? 0.0 : scheduling::greatest_finite),
            chain.fits(Followed, "canvas.fields"),
            scheduling::within("canvas.reach", canvas.reach, 0.0, std::numeric_limits<double>::infinity()));
    }

    template <typename Effect>
    auto with_tables(Effect effect, std::initializer_list<Effect_table> tables) -> Effect;

    auto drawn(effect_backing backing, std::span<const char> even, std::span<const char> varied, scheduling::Record record, float weight = 1.0F) -> scheduling::Plan;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EXTENTS]

inline auto pixel_share(packed_float2 extent, packed_float2 texel = {1.0F, 1.0F}) -> float { return std::max(texel.x, texel.y) / std::max(std::min(extent.x, extent.y), 1.0e-4F); }

// --- [CHAINS]

template <typename Item>
auto read_at(std::span<const std::byte> bytes, std::size_t place) -> Item {
    Item item{};
    std::ranges::copy(bytes.subspan(place, sizeof(Item)), std::as_writable_bytes(std::span{&item, 1UZ}).begin());
    return item;
}

inline auto follower_of(const scheduling::Field_view& fields, std::size_t control) -> std::optional<std::size_t> {
    const auto& [header, chain] = fields;

    struct Walk {
        std::size_t place{};
        std::optional<std::size_t> found{};
    };

    return std::ranges::fold_left(std::views::indices(header.steps), Walk{.place = sizeof(field_chain_header)}, [&](const Walk& walk, std::uint32_t) {
        const auto step = read_at<field_step>(chain, walk.place);
        const auto rows = std::views::indices(std::size_t{step.followers})
                          | std::views::transform([&](std::size_t index) { return walk.place + sizeof(field_step) + ((step.own + index) * sizeof(field_follower)); });
        const auto match = std::ranges::find_if(rows, [&](std::size_t row) { return read_at<field_follower>(chain, row).offset == control; });
        return Walk{.place = walk.place + step.stride, .found = match != rows.end() ? std::optional{*match} : walk.found};
    }).found;
}

// --- [RECORDS]

template <typename Effect>
auto behind(const Effect& effect, std::span<const std::byte> rows) -> scheduling::Record {
    constexpr auto alignment = sizeof(parameter_step);
    constexpr auto room = scheduling::aligned(sizeof(Effect), alignment) - sizeof(Effect);
    constexpr std::array<std::byte, room> padding{};
    return scheduling::Record{effect, std::span{padding}.first(rows.empty() ? 0UZ : room), rows};
}

// --- [PASSES]

inline auto table(scheduling::Plan& plan, std::uint32_t role) -> scheduling::Resource { return plan.supplied(role, scheduling::standing_whole(scheduling::plane(scheduling_format_any, 0U, 0U))); }

inline auto draw(scheduling::Plan& plan, std::uint32_t picture, Effect_look look, const scheduling::Field_view& fields = {}) -> void {
    constexpr auto images_place = 3UZ;
    const auto& [header, chain] = fields;
    const bool varies = header.steps > 0U;
    const auto own = look.own == scheduling::Resource::none ? 0U : 1U;
    const auto count = header.pictures + own;
    look.placement.image = own > 0U ? count : 0U;
    look.placement.chain = varies ? effect_placement_chain_offset(count) : 0U;
    const auto parts = std::views::repeat(effect_picture_part{.area = {0.0F, 0.0F, 1.0F, 1.0F}, .lanes = 4U}, count);
    scheduling::Reads reads{
        .resources = {look.beneath, look.levels},
        .constants = std::vector<scheduling_constant>(std::size_t{varies}, fields.kinds()),
        .handles = std::move(look.handles),
        .reach = {look.reach, look.reach}
    };
    reads.handles.reserve(reads.handles.size() + count);
    std::ranges::for_each(std::views::indices(count), [&](std::uint32_t slot) {
        const auto image = slot < header.pictures ? table(plan, look.followed + slot) : look.own;
        reads.handles.push_back({.record = images_place, .offset = slot * sizeof(shading_texture_table), .texture = image});
    });
    reads.records.reserve(images_place + 2UZ);
    reads.records.emplace_back(look.placement, parts, chain);
    reads.records.push_back(std::move(look.record));
    reads.records.push_back(scheduling::listed(look.colors, simd_half4{}));
    reads.records.emplace_back().bytes.resize(std::max(count, 1U) * sizeof(shading_texture_table));
    reads.records.emplace_back(
        std::array{static_cast<std::uint32_t>(reads.records[0].bytes.size()), static_cast<std::uint32_t>(reads.records[1].bytes.size()), static_cast<std::uint32_t>(look.colors.size()), count});
    plan.output({.function = look.function, .weight = look.weight}, scheduling::as_role(picture, plan.picture()), reads);
}

// --- [CANVAS]

template <std::uint32_t Picture, std::uint32_t Scene, std::uint32_t Followed>
auto Canvas<Picture, Scene, Followed>::follows(std::size_t control) const -> bool {
    return follower_of(chain, control).has_value();
}

template <std::uint32_t Picture, std::uint32_t Scene, std::uint32_t Followed>
template <typename Effect>
auto Canvas<Picture, Scene, Followed>::with_tables(Effect effect, std::initializer_list<Effect_table> tables) -> Effect {
    constexpr shading_texture_table bound{.handle = 1U};
    const auto held = [&](const Effect_table& entry) { return plan.holds(entry.role); };
    std::ranges::for_each(tables | std::views::filter(held), [&](const Effect_table& entry) {
        std::ranges::copy(std::as_bytes(std::span{&bound, 1UZ}), std::as_writable_bytes(std::span{&effect, 1UZ}).subspan(entry.offset).begin());
        handles.push_back({.record = 1U, .offset = entry.offset, .texture = table(plan, entry.role)});
    });
    return effect;
}

template <std::uint32_t Picture, std::uint32_t Scene, std::uint32_t Followed>
auto Canvas<Picture, Scene, Followed>::drawn(effect_backing backing, std::span<const char> even, std::span<const char> varied, scheduling::Record record, float weight) -> scheduling::Plan {
    const packed_float2 first{static_cast<float>(canvas.origin.x), static_cast<float>(canvas.origin.y)};
    const effect_placement placement{
        .mix = 1.0F,
        .reads = 1U,
        .shutter = canvas.shutter,
        .blending = {.white = 1.0F},
        .margin = {-first.x, -first.y, first.x + static_cast<float>(request.width) - static_cast<float>(whole.x), first.y + static_cast<float>(request.height) - static_cast<float>(whole.y)},
        .time = canvas.time,
        .texel = {1.0F, 1.0F},
        .encoding = canvas.encoding,
        .across = shading_texture_wrap_clamp,
        .down = shading_texture_wrap_clamp,
        .backing = backing,
        .apart = 1U
    };
    draw(plan,
        Picture,
        {.function = (chain.header.steps > 0U ? varied : even).data(),
            .placement = placement,
            .record = std::move(record),
            .handles = std::move(handles),
            .colors = data::outcomes::borrowed(canvas.colors, canvas.color_count),
            .followed = Followed,
            .beneath = beneath,
            .reach = std::isfinite(canvas.reach) ? scheduling::around(scheduling::texels(canvas.reach)) : scheduling::everywhere,
            .weight = weight},
        chain);
    return std::move(plan);
}

}
