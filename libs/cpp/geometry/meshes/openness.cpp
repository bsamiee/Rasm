#include "openness.h"

#include <Eigen/Core>
#include <algorithm>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <numbers>
#include <ranges>

#include "graphics/shading/primitives.h"
#include "scene.hpp"

namespace geometry::meshes {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Received {
    Eigen::Vector3f way{Eigen::Vector3f::Zero()};
    float open{};
    float whole{};
    float arriving{};
    float facing{};

    auto operator+(const Received& other) const -> Received {
        return {.way = way + other.way, .open = open + other.open, .whole = whole + other.whole, .arriving = arriving + other.arriving, .facing = facing + other.facing};
    }
};

struct Exposure {
    packed_float4 open;
    float received;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto key_of(const Eigen::Vector3f& place) -> std::uint64_t {
    return std::ranges::fold_left(place, std::uint64_t{}, [](std::uint64_t held, float lane) static { return mixed(held, std::bit_cast<std::uint32_t>(lane)); });
}

auto exposure(const mesh_scene& scene, const mesh_openness& asked, const Surface_point& point) -> Exposure {
    constexpr auto faint = 1.0e-6F;
    const Eigen::Vector3f face = point.face();
    const Eigen::Vector3f stated = vector_of(asked.toward);
    const bool own = stated.isZero();
    const Eigen::Vector3f center = own ? face : Eigen::Vector3f{stated.normalized()};
    const Eigen::Vector3f origin = lifted(point.place(), face);
    const float narrow = std::cos(asked.spread);
    const float level = std::max(0.0F, narrow);
    const float reach = asked.reach > 0.0F ? asked.reach : std::numeric_limits<float>::infinity();
    const auto key = key_of(origin);
    const auto seen = [&](std::uint32_t index) {
        const Eigen::Vector2f share = spread_point(key, index);
        const float cosine = own ? std::sqrt(1.0F - share.x() * (1.0F - level * level)) : 1.0F - share.x() * (1.0F - narrow);
        const Eigen::Vector3f way = direction_about(center, cosine, 2.0F * std::numbers::pi_v<float> * share.y());
        const float struck = std::max(0.0F, own ? 1.0F : way.dot(face)) + faint;
        const float open = way.dot(face) >= 0.0F && !scene.blocked(origin, way, reach) ? 1.0F : 0.0F;
        return Received{.way = (open * struck) * way, .open = open * struck, .whole = struck, .arriving = open * (struck - faint), .facing = std::max(0.0F, own ? 1.0F : cosine)};
    };
    const auto sum = std::ranges::fold_left(std::views::indices(asked.samples) | std::views::transform(seen), Received{}, std::plus{});
    const Eigen::Vector3f way = point.axes(asked.space) * (sum.way.isZero() ? face : Eigen::Vector3f{sum.way.stableNormalized()});
    return {.open = {way.x(), way.y(), way.z(), sum.open / sum.whole}, .received = sum.facing > 0.0F ? sum.arriving / sum.facing : 0.0F};
}

auto depth(const mesh_scene& scene, const mesh_thickness& asked, const Surface_point& point) -> float {
    const Eigen::Vector3f inward = -point.face();
    const Eigen::Vector3f origin = lifted(point.place(), inward);
    const float sine = std::sin(asked.spread);
    const auto key = key_of(origin);
    const auto thinness = [&](std::uint32_t index) {
        const Eigen::Vector2f share = spread_point(key, index);
        const float cosine = std::sqrt(1.0F - share.x() * sine * sine);
        const Eigen::Vector3f way = direction_about(inward, cosine, 2.0F * std::numbers::pi_v<float> * share.y());
        const float reach = asked.reach > 0.0F ? asked.reach / cosine : std::numeric_limits<float>::infinity();
        return scene.cast(origin, way, reach)
            .transform([&](const Hit& hit) { return 1.0F / std::max(cosine * hit.distance, std::numeric_limits<float>::min()); })
            .value_or(asked.reach > 0.0F ? 1.0F / asked.reach : 0.0F);
    };
    const float sum = std::ranges::fold_left(std::views::indices(asked.samples) | std::views::transform(thinness), 0.0F, std::plus{});
    return sum > 0.0F ? static_cast<float>(asked.samples) / sum : 0.0F;
}

}

}

extern "C" mesh_status mesh_openness_measure(
    const mesh_scene* scene, const mesh_site* _Nullable sites, size_t count, const mesh_openness* openness, packed_float4* _Nullable open, float* _Nullable received) noexcept {
    return geometry::meshes::boundary([&] {
        const auto rows = geometry::meshes::elements(sites, count);
        const auto shares = geometry::meshes::wanted(open, count);
        const auto arrivals = geometry::meshes::wanted(received, count);
        const bool stated = openness->samples > 0U && openness->spread >= 0.0F && openness->spread <= std::numbers::pi_v<float> && openness->reach >= 0.0F && openness->space <= mesh_space_texture;
        const auto measure = [&](std::size_t index) {
            const auto found = scene->at((*rows)[index])
                                   .transform([&](const geometry::meshes::Surface_point& point) { return geometry::meshes::exposure(*scene, *openness, point); })
                                   .value_or(geometry::meshes::Exposure{.open = {0.0F, 0.0F, 1.0F, 1.0F}, .received = 1.0F});
            geometry::meshes::put(shares, index, [&] { return found.open; });
            geometry::meshes::put(arrivals, index, [&] { return found.received; });
        };
        return rows && stated ? geometry::meshes::each(count, geometry::meshes::sites_per_task / 16UZ, {}, measure) : mesh_status_invalid;
    });
}

extern "C" mesh_status mesh_thickness_measure(const mesh_scene* scene, const mesh_site* _Nullable sites, size_t count, const mesh_thickness* thickness, float* _Nullable depths) noexcept {
    return geometry::meshes::boundary([&] {
        const bool stated = thickness->samples > 0U && thickness->spread >= 0.0F && thickness->spread < 0.5F * std::numbers::pi_v<float> && thickness->reach >= 0.0F;
        return stated ? geometry::meshes::measured(*scene,
                            geometry::meshes::elements(sites, count),
                            geometry::meshes::elements(depths, count),
                            0.0F,
                            [&](const geometry::meshes::Surface_point& point) { return geometry::meshes::depth(*scene, *thickness, point); })
                      : mesh_status_invalid;
    });
}
