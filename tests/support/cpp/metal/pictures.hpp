#pragma once

#include <CoreFoundation/CoreFoundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/scheduling/queue.h"
#include "graphics/session/session.h"
#include "graphics/vector/drawings.h"

namespace test::metal {

// --- [TYPES] ---------------------------------------------------------------------------

struct Kept_object {
    void* _Nullable held;

    explicit Kept_object(void* _Nullable object)
        : held{object} {}

    Kept_object(const Kept_object&) = delete;

    Kept_object(Kept_object&& other) noexcept
        : held{std::exchange(other.held, nullptr)} {}

    auto operator=(Kept_object other) noexcept -> Kept_object& {
        std::swap(held, other.held);
        return *this;
    }

    ~Kept_object() {
        std::ranges::for_each(std::views::repeat(held, held != nullptr ? 1 : 0), [](void* object) static { CFRelease(object); });
    }
};

class Picture_run {
public:
    Picture_run(graphics_session* _Nonnull session, id<MTLDevice> _Nonnull device, std::span<const std::byte> block, std::vector<vector_view> views, std::uint32_t width, std::uint32_t height)
        : session_{session},
          device_{device},
          block_{block},
          drawing_{[device newBufferWithBytes:block.data() length:block.size() options:MTLResourceStorageModeShared]},
          views_{std::move(views)},
          width_{width},
          height_{height} {
        resources_[vector_picture_role_drawing].object = drawing_;
    }

    auto forget() -> void {
        counts_.clear();
        release();
    }

    auto draw(vector_picture_role role, id<MTLTexture> _Nonnull target) -> std::expected<void, std::string> { return filled(role, target); }

    auto hits(std::span<const packed_float2> points, std::uint32_t hit_count, float reach) -> std::expected<std::vector<vector_hit>, std::string> {
        const auto rows = points.size() * hit_count;
        const id<MTLBuffer> answers = [device_ newBufferWithLength:rows * sizeof(vector_hit) options:MTLResourceStorageModeShared];
        query_ = {.view = 0U, .point_count = static_cast<std::uint32_t>(points.size()), .hit_count = hit_count, .reach = reach};
        resources_[vector_picture_role_points].object = [device_ newBufferWithBytes:points.data() length:points.size_bytes() options:MTLResourceStorageModeShared];
        return filled(vector_picture_role_hits, answers).transform([&] {
            const std::span held{static_cast<const vector_hit*>(answers.contents), rows};
            return std::vector(held.begin(), held.end());
        });
    }

private:
    static auto failed(const char* step, const scheduling_refusal& refusal) -> std::unexpected<std::string> {
        return std::unexpected{std::format("{} refused {} row {}: {}", step, refusal.control != nullptr ? refusal.control : "the drawing", refusal.row, refusal.value)};
    }

    auto filled(vector_picture_role role, id<MTLResource> _Nonnull target) -> std::expected<void, std::string> {
        constexpr auto most_asks = 8;
        resources_[role].object = target;
        auto outcome = std::expected<bool, std::string>{true};
        std::ranges::for_each(std::views::indices(most_asks) | std::views::take_while([&](int) { return outcome.value_or(false); }), [&](int) { outcome = ask(role); });
        resources_[role].object = nil;
        return outcome.and_then([](bool counting) static -> std::expected<void, std::string> {
            return counting ? std::expected<void, std::string>{std::unexpected{"the counts never settled"}} : std::expected<void, std::string>{};
        });
    }

    auto release() -> void {
        std::ranges::fill(std::span{resources_}.subspan(vector_picture_role_counts), graphics_resource{});
        kept_.clear();
    }

    auto ask(vector_picture_role role) -> std::expected<bool, std::string> {
        const auto bit = [](std::size_t at) static { return std::uint64_t{1} << at; };
        const auto given = [&](std::size_t at) { return at != role && at != vector_picture_role_counts && resources_[at].object != nil; };
        const auto held = std::ranges::fold_left(std::views::indices(resources_.size()) | std::views::filter(given) | std::views::transform(bit), std::uint64_t{}, std::bit_or{});
        const vector_viewing viewing{
            .drawing = block_.data(), .views = views_.data(), .view_count = views_.size(), .counts = counts_.empty() ? nullptr : counts_.data(), .counts_size = counts_.size(), .query = query_
        };
        const scheduling_request request{.width = width_, .height = height_, .held = held, .wanted = bit(role)};
        scheduling_refusal refusal{};
        const auto size = vector_picture_plan(&viewing, &request, nullptr, 0U, &refusal);
        std::vector<std::max_align_t> storage(size / sizeof(std::max_align_t) + 1U);
        const auto written = size > 0U ? vector_picture_plan(&viewing, &request, storage.data(), size, &refusal) : 0UZ;
        return written == 0U ? failed("the plan", refusal) : run(viewing, request, *static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan))));
    }

    auto run(const vector_viewing& viewing, const scheduling_request& request, const scheduling_plan& plan) -> std::expected<bool, std::string> {
        const std::span stated{plan.resources, plan.resource_count};
        const auto found =
            std::ranges::find_if(stated, [](const scheduling_resource& resource) static { return resource.source == scheduling_source_caller && resource.role == vector_picture_role_counts; });
        const bool counting = found != stated.end();
        const id<MTLBuffer> read = counting ? [device_ newBufferWithLength:found->bytes options:MTLResourceStorageModeShared] : nil;
        std::ranges::for_each(std::views::repeat(this, counting ? 1 : 0), &Picture_run::release);
        resources_[vector_picture_role_counts].object = read;
        const auto supplied = resources_;
        const graphics_operation operation{
            .planner = graphics::scheduling::planner_of<vector_picture_plan>, .record = &viewing, .request = request, .resources = resources_.data(), .resource_count = resources_.size()
        };
        const auto status = graphics_session_run(session_, &operation, 1U, nullptr, nullptr);
        std::ranges::for_each(std::views::indices(resources_.size()) | std::views::filter([&](std::size_t at) { return resources_[at].object != supplied[at].object; }),
            [&](std::size_t at) { kept_.emplace_back((__bridge void*)resources_[at].object); });
        const std::span bytes{static_cast<const std::byte*>(read.contents), read.length};
        counts_ = counting ? std::vector(bytes.begin(), bytes.end()) : std::move(counts_);
        resources_[vector_picture_role_counts].object = nil;
        return status == scheduling_status_done ? std::expected<bool, std::string>{counting} : std::unexpected{std::format("the run ended with status {}", std::to_underlying(status))};
    }

    graphics_session* _Nonnull session_;
    id<MTLDevice> _Nonnull device_;
    std::span<const std::byte> block_;
    id<MTLBuffer> _Nonnull drawing_;
    std::vector<vector_view> views_;
    std::uint32_t width_;
    std::uint32_t height_;
    vector_query query_{};
    std::vector<Kept_object> kept_{};
    std::vector<graphics_resource> resources_ = std::vector<graphics_resource>(vector_picture_role_ramps + 1UZ);
    std::vector<std::byte> counts_{};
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
