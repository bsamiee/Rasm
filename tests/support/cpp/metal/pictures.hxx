#pragma once

#include <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/scheduling/queue.h"
#include "graphics/session/session.h"
#include "graphics/vector/drawings.h"

namespace test::metal {

// --- [TYPES] ---------------------------------------------------------------------------

class Picture_run {
public:
    Picture_run(
        graphics_session& session [[clang::lifetimebound]], id<MTLDevice> _Nonnull device, std::span<const std::byte> block, std::vector<vector_view> views, std::uint32_t width, std::uint32_t height)
        : session_{std::addressof(session)}, device_{device}, views_{std::move(views)}, width_{width}, height_{height} {
        resources_[vector_picture_role_drawing] = [device newBufferWithBytes:block.data() length:block.size() options:MTLResourceStorageModeShared];
    }

    auto forget() -> void {
        counts_ = nil;
        release();
    }

    auto draw(vector_picture_role role, id<MTLResource> _Nullable target) -> std::expected<void, std::string> {
        constexpr auto most_asks = 8U;
        const bool ready = resources_[vector_picture_role_drawing] != nil && target != nil && (role != vector_picture_role_hits || resources_[vector_picture_role_points] != nil);
        const auto next = [&](unsigned left) -> std::expected<std::optional<unsigned>, std::string> {
            return left == 0U ? std::unexpected{std::string{"the counts never settled"}} : ask(role).transform([left](bool counting) { return counting ? std::optional{left - 1U} : std::nullopt; });
        };
        resources_[role] = target;
        const auto result = ready ? data::outcomes::iterate(most_asks, next).transform([](unsigned) static {}) : std::expected<void, std::string>{std::unexpect, "missing picture buffer"};
        resources_[role] = nil;
        return result;
    }

    auto hits(std::span<const packed_float2> points, std::uint32_t hit_count, float reach) -> std::expected<std::vector<vector_hit>, std::string> {
        const auto rows = points.size() * hit_count;
        const id<MTLBuffer> answers = [device_ newBufferWithLength:rows * sizeof(vector_hit) options:MTLResourceStorageModeShared];
        query_ = {.view = 0U, .point_count = static_cast<std::uint32_t>(points.size()), .hit_count = hit_count, .reach = reach};
        resources_[vector_picture_role_points] = [device_ newBufferWithBytes:points.data() length:points.size_bytes() options:MTLResourceStorageModeShared];
        return draw(vector_picture_role_hits, answers).transform([&] {
            const auto held = data::outcomes::borrowed(static_cast<const vector_hit*>(answers.contents), rows);
            return std::vector(held.begin(), held.end());
        });
    }

private:
    auto release() -> void { std::ranges::fill(std::span{resources_}.subspan(vector_picture_role_levels), nil); }

    auto ask(vector_picture_role role) -> std::expected<bool, std::string> {
        const auto bit = [](std::size_t at) static { return graphics::scheduling::role_mask(at); };
        const auto given = [&](std::size_t at) { return at != role && at != vector_picture_role_counts && resources_[at] != nil; };
        const auto held = std::ranges::fold_left(std::views::indices(resources_.size()) | std::views::filter(given) | std::views::transform(bit), std::uint64_t{}, std::bit_or{});
        const auto drawing = static_cast<id<MTLBuffer>>(resources_[vector_picture_role_drawing]);
        const vector_viewing viewing{.drawing = drawing.contents, .views = views_.data(), .view_count = views_.size(), .counts = counts_.contents, .counts_size = counts_.length, .query = query_};
        const scheduling_request request{.width = width_, .height = height_, .held = held, .wanted = bit(role)};
        scheduling_refusal refusal{};
        const auto size = vector_picture_plan(&viewing, &request, nullptr, 0U, &refusal);
        std::vector<std::max_align_t> storage(size / sizeof(std::max_align_t) + 1U);
        const auto written = size > 0U ? vector_picture_plan(&viewing, &request, storage.data(), size, &refusal) : 0UZ;
        return written == 0U ? std::unexpected{std::format("the plan refused {} row {}: {}", refusal.control != nullptr ? refusal.control : "the drawing", refusal.row, refusal.value)}
                             : run(viewing, request, *static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan))));
    }

    auto run(const vector_viewing& viewing, const scheduling_request& request, const scheduling_plan& plan) -> std::expected<bool, std::string> {
        const auto stated = data::outcomes::borrowed(plan.resources, plan.resource_count);
        const auto found =
            std::ranges::find_if(stated, [](const scheduling_resource& resource) static { return resource.source == scheduling_source_caller && resource.role == vector_picture_role_counts; });
        const auto counts = data::outcomes::borrowed(found, stated.end()).transform([&](const scheduling_resource& resource) {
            release();
            return [device_ newBufferWithLength:resource.bytes options:MTLResourceStorageModeShared];
        });
        std::array<graphics_resource, roles> supplied{};
        std::ranges::transform(resources_, supplied.begin(), [](id<MTLResource> resource) static { return graphics_resource{.object = resource}; });
        supplied[vector_picture_role_counts].object = counts.value_or(nil);
        const graphics_operation operation{
            .planner = graphics::scheduling::planner_of<vector_picture_plan>, .record = &viewing, .request = request, .resources = supplied.data(), .resource_count = supplied.size()
        };
        const auto status = counts && *counts == nil ? scheduling_status_out_of_memory : graphics_session_run(session_, &operation, 1U, nullptr, nullptr);
        const auto changed = [&](std::size_t at) { return at != vector_picture_role_counts && resources_[at] != supplied[at].object; };
        std::ranges::for_each(std::views::indices(roles) | std::views::filter(changed), [&](std::size_t at) { resources_[at] = CFBridgingRelease((__bridge CFTypeRef)supplied[at].object); });
        return data::outcomes::require(status == scheduling_status_done, [status] { return std::unexpected{std::format("the run ended with status {}", std::to_underlying(status))}; }).transform([&] {
            counts_ = counts.value_or(counts_);
            return counts.has_value();
        });
    }

    static constexpr auto roles = vector_picture_role_ramps + 1UZ;
    graphics_session* _Nonnull session_;
    id<MTLDevice> _Nonnull device_;
    id<MTLBuffer> _Nullable counts_{};
    std::vector<vector_view> views_;
    std::uint32_t width_;
    std::uint32_t height_;
    vector_query query_{};
    std::array<id<MTLResource>, roles> resources_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto block_of(const vector_drawing& drawing) -> std::expected<std::vector<std::byte>, std::string> {
    scheduling_refusal refusal{};
    std::vector<std::byte> block(vector_drawing_write(&drawing, nullptr, nullptr, nullptr, 0U, &refusal));
    const auto written = vector_drawing_write(&drawing, nullptr, nullptr, block.data(), block.size(), &refusal);
    return written > 0U ? std::expected<std::vector<std::byte>, std::string>{std::move(block)}
                        : std::unexpected{std::format("the drawing was refused at {} row {}: {}", refusal.control != nullptr ? refusal.control : "memory", refusal.row, refusal.value)};
}

}
