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

struct Way_out {
    float thinness{};
    Hit end{.site = {.body = absent, .triangle = 0U, .weights = {}, .coverage = 0.0F}, .distance = std::numeric_limits<float>::infinity()};
};

struct Depth {
    float meters;
    mesh_site end;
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

auto depth(const mesh_scene& scene, const mesh_thickness& asked, const Surface_point& point) -> Depth {
    const Eigen::Vector3f inward = -point.face();
    const Eigen::Vector3f origin = lifted(point.place(), inward);
    const float sine = std::sin(asked.spread);
    const auto key = key_of(origin);
    const auto way_out = [&](std::uint32_t index) {
        const Eigen::Vector2f share = spread_point(key, index);
        const float cosine = std::sqrt(1.0F - share.x() * sine * sine);
        const Eigen::Vector3f way = direction_about(inward, cosine, 2.0F * std::numbers::pi_v<float> * share.y());
        const float reach = asked.reach > 0.0F ? asked.reach / cosine : std::numeric_limits<float>::infinity();
        return scene.cast(origin, way, reach)
            .transform([&](const Hit& hit) { return Way_out{.thinness = 1.0F / std::max(cosine * hit.distance, std::numeric_limits<float>::min()), .end = hit}; })
            .value_or(Way_out{.thinness = asked.reach > 0.0F ? 1.0F / asked.reach : 0.0F});
    };
    const auto ways = std::ranges::fold_left(std::views::indices(asked.samples) | std::views::transform(way_out), Way_out{}, [](const Way_out& held, const Way_out& next) static {
        return Way_out{.thinness = held.thinness + next.thinness, .end = next.end.distance < held.end.distance ? next.end : held.end};
    });
    return {.meters = ways.thinness > 0.0F ? static_cast<float>(asked.samples) / ways.thinness : 0.0F, .end = ways.end.site};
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

extern "C" mesh_status mesh_thickness_measure(
    const mesh_scene* scene, const mesh_site* _Nullable sites, size_t count, const mesh_thickness* thickness, float* _Nullable depths, mesh_site* _Nullable ends) noexcept {
    return geometry::meshes::boundary([&] {
        const auto rows = geometry::meshes::elements(sites, count);
        const auto meters = geometry::meshes::wanted(depths, count);
        const auto places = geometry::meshes::wanted(ends, count);
        const bool stated = thickness->samples > 0U && thickness->spread >= 0.0F && thickness->spread < 0.5F * std::numbers::pi_v<float> && thickness->reach >= 0.0F;
        const auto measure = [&](std::size_t index) {
            const auto found = scene->at((*rows)[index])
                                   .transform([&](const geometry::meshes::Surface_point& point) { return geometry::meshes::depth(*scene, *thickness, point); })
                                   .value_or(geometry::meshes::Depth{.meters = 0.0F, .end = geometry::meshes::Way_out{}.end.site});
            geometry::meshes::put(meters, index, [&] { return found.meters; });
            geometry::meshes::put(places, index, [&] { return found.end; });
        };
        return rows && stated ? geometry::meshes::each(count, geometry::meshes::sites_per_task / 16UZ, {}, measure) : mesh_status_invalid;
    });
}
