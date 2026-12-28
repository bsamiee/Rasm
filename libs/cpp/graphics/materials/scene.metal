#include <metal_curves>
#include <metal_raytracing>
#include <metal_stdlib>

#include "graphics/imaging/camera/lens.h"
#include "graphics/imaging/relief/sight.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/surfaces/fiber.h"
#include "graphics/shading/surfaces/flakes.h"
#include "graphics/shading/surfaces/layers.h"
#include "graphics/shading/surfaces/lit_surface.h"
#include "graphics/shading/surfaces/lobes.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/textures.h"
#include "graphics/viewport/view.h"
#include "graphics/viewport/visibility.h"
#include "scene.hxx"
#include "texel.h"

namespace {

using graphics::shading::basis;
using graphics::shading::box_interval;
using graphics::shading::Bsdf_sample;
using graphics::shading::Bsdf_value;
using graphics::shading::cap_direction;
using graphics::shading::cone_sample;
using graphics::shading::diffusion_of;
using graphics::shading::Environment;
using graphics::shading::Fiber;
using graphics::shading::Flakes;
using graphics::shading::Glints;
using graphics::shading::Interior;
using graphics::shading::Lamps;
using graphics::shading::Light_sample;
using graphics::shading::Lit_surface;
using graphics::shading::Masked_room;
using graphics::shading::Masks;
using graphics::shading::Medium;
using graphics::shading::Microfacets;
using graphics::shading::Mirror_lobe;
using graphics::shading::octahedral_direction;
using graphics::shading::Ray_interval;
using graphics::shading::Received;
using graphics::shading::sample_position;
using graphics::shading::Seen_lamp;
using graphics::shading::Seen_light;
using graphics::shading::Shading_context;
using graphics::shading::slab_of;
using graphics::shading::Studio;
using graphics::shading::surface_delta;
using graphics::shading::Surroundings;
using graphics::shading::Tangent_plane;
using graphics::shading::wavelength_bundle;
using graphics::shading::wavelength_lanes;

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint shaded_rows = __builtin_offsetof(material_texel, pores) / sizeof(float4);
constexpr constant uint covariance_row = material_property_slope_covariance / 4U;
constexpr constant uint opacity_row = material_property_geometry_opacity / 4U;
constexpr constant uint opacity_lane = material_property_geometry_opacity % 4U;
constexpr constant uint relief_row = material_property_coat_height / 4U;
constexpr constant uint sheet_row = material_property_sheet_height / 4U;

enum : uint { support, sheet_face = 4U, sheet_back, sheet_rim };

constexpr constant uint relief_most_steps = 2048U;
constexpr constant uint relief_most_pieces = 8U;
constexpr constant uint relief_most_walks = 16U;
constexpr constant uint plane_most_faces = 12U;
constexpr constant uint certain_bounces = 3U;
constexpr constant uint lens_draw = 3U * (material_most_bounces + 2U);
constexpr constant uint clear_panes = 8U;
constexpr constant float shortest_step = 0x1p-18F;

enum : uint { guide_normals, guide_diffuse, guide_specular, guide_depths, guide_motions, guide_roughness, guide_reflections, guide_changes, guide_planes };

auto has_state(const material_path& path, const material_path_state state) -> bool { return (path.state & state) != 0U; }

}

// --- [TYPES] ---------------------------------------------------------------------------

struct Ray_payload {
    float3 passed;
    float4 met MEANING("Two shares of the triangle, the height, and the cut side counted from 1, where relief was met last");
    float exterior_ior;
    uint draw;
    bool shadows;
    bool beneath;
};

struct Relief_intersection {
    bool accepted [[accept_intersection]];
    float distance [[distance]];
};

namespace {

struct Hit {
    float distance = INFINITY;
    uint instance = 0U;
    uint part = 0U;
    uint primitive = 0U;
    float3 at MEANING("Shares of the second and third corner of a triangle and the height over it, or the place along a strand") = float3(0.0F);
    uint side MEANING("0 for the support, 1 through 3 for an edge opposite that corner, then the face, back or rim of a free sheet") = 0U;
    bool strand = false;
    bool raised = false;

    auto missed() const -> bool { return distance == INFINITY; }
};

struct Patch {
    Tangent_plane plane;
    float3 point;
    float3 local;
    float2 place;
    float extent;
    float radius = 0.0F;
    uint sheet = support;
    float grain MEANING("Breadth of the smallest facet of its relief in meters, 0 for a smooth surface") = 0.0F;

    MEANING("Share of a side rather than a top as a facet rises from two to four times its run") auto wall() const -> float {
        const auto steepness = [&] {
            const float cosine = metal::dot(plane.geometric_normal(), plane.outward);
            return metal::smoothstep(4.0F, 16.0F, safe_div(1.0F, cosine * cosine, INFINITY) - 1.0F);
        };
        return grain > 0.0F && sheet == support ? steepness() : 0.0F;
    }
};

struct Shell_path {
    Ray_interval span{INFINITY, -INFINITY};
    float3 first = float3(0.0F);
    float3 last = float3(0.0F);
    uint2 sides MEANING("Edges the ray comes in and goes out over, by the corner each faces, counted from 1. 0 for the bottom and the top") = uint2(0U);

    auto missed() const -> bool { return !(span.first <= span.last); }
};

struct Opening {
    float3 passed;
    bool stops;
};

struct Formed_rows {
    metal::texture2d_array<float, metal::access::read> rows;
    metal::texture2d<uint, metal::access::read> parts;
    ulong held;

    auto shows(const uint2 pixel, const uint part) const -> bool { return held != 0UL && parts.read(pixel).x == part; }

    [[gnu::always_inline]] auto texel(const device material_part& part, const uint2 pixel) const -> material_texel {
        const auto found = collected<material_texel_rows>(
            [&](const uint at) { return (held >> at & 1UL) != 0UL ? rows.read(pixel, material_row_slice(held, at)) : reinterpret_cast<const device float4*>(&part.uniform_texel)[at]; });
        return reinterpret_cast<const thread material_texel&>(found);
    }
};

struct Shading_point {
    Lit_surface texel;
    Patch patch;

    auto is_strand() const -> bool { return patch.radius > 0.0F; }

    auto agrees(const float3 direction) const -> bool { return is_strand() || texel.agrees(direction); }

    auto is_back_side(const float3 direction) const -> bool { return !is_strand() && metal::dot(direction, texel.outward) < 0.0F; }

    auto is_straight_transmission(const float3 direction) const -> bool { return texel.is_clear_pane() && is_back_side(direction); }

    auto is_beneath(const float3 direction) const -> bool { return !is_strand() && metal::dot(direction, patch.plane.outward) < 0.0F; }

    auto lifted(const float3 direction) const -> float3 {
        const float3 across = direction - metal::dot(direction, patch.plane.across) * patch.plane.across;
        const float chord = metal::max(-2.0F * safe_div(metal::dot(across, texel.outward), metal::length_squared(across)), 0.0F) * float(is_strand());
        const float3 outward = texel.outward + chord * across;
        return graphics::shading::lifted(patch.point + chord * patch.radius * direction, metal::copysign(1.0F, metal::dot(direction, outward)) * outward, shortest_step * patch.extent);
    }

    [[gnu::always_inline]] auto surrounded(const material_path path, const float3 direction, const bool enters = false) const -> material_path {
        const bool passes = !is_strand() && texel.crosses(direction);
        const auto entered = [&](const Interior inside) __attribute__((always_inline)) {
            return with<&material_path::absorption, &material_path::scattering, &material_path::asymmetry>(path, inside.medium.absorption, inside.medium.scattering, inside.asymmetry);
        };
        return !enters && has_state(path, material_path_state_buried) ? entered(Interior{}) : enters || passes ? entered(texel.interior(enters)) : path;
    }
};

struct Lit_sample {
    Light_sample light;
    Seen_lamp lamp;
    bool sky = false;
};

struct Scene_room {
    constant material_path_view* view;
    float3 point;

    [[gnu::noinline]] auto arriving(const Mirror_lobe& lobe) const -> float3 {
        const bool reflects = !lobe.diffuse && !metal::is_null_texture(view->reflection.radiance);
        const Environment sky{reflects ? view->reflection : view->environment};
        return view->round == 0U ? Masked_room{sky, Masks{view->masks, view->mask_count}, point}.arriving(lobe) : float3(0.0F);
    }
};

struct Exciting_light {
    float3 direction;
    float3 passed;
    Seen_lamp lamp;

    template <typename Response>
    auto received(const Mirror_lobe lobe, const Response, const shading_fluorescence body = {}) const -> Received {
        const float facing = lobe.diffuse ? M_1_PI_F * metal::max(metal::dot(lobe.axis, direction), 0.0F) : 0.0F;
        return {float3(0.0F), facing > 0.0F ? lamp.fluoresced(body, facing * passed) : float3(0.0F)};
    }

    static auto arriving(const Mirror_lobe) -> float3 { return float3(0.0F); }

    template <typename Response>
    static auto gathered(const Response) -> float3 {
        return float3(0.0F);
    }
};

struct Shown_surface {
    Shading_point at;
    Hit hit;
    float3 passed;

    auto reflectance(const int part) const -> float3 { return hit.missed() ? float3(0.0F) : passed * at.texel.reflectances()[part]; }
};

struct Path_segment {
    material_path path;
    Hit hit;
};

template <typename Response>
struct Scattering_response {
    Response response;

    [[gnu::noinline]] auto scattered(const float3 light) const thread -> Bsdf_value { return response.evaluate(light); }

    [[gnu::noinline]] auto sample(const float3 random) const thread -> Bsdf_sample {
        return response.sample(random, [&](const float3 light) { return scattered(light); });
    }

    [[gnu::noinline]] auto glowing(const thread Exciting_light& light) const thread -> float3 { return response.lobes.lit(light).radiance; }
};

template <typename Response>
Scattering_response(Response) -> Scattering_response<Response>;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CAMERA]

auto pixel_footprint(constant shading_camera_view& camera, const float2 pixel, const Patch& patch) -> metal::float2x2 {
    const float3 normal = patch.plane.geometric_normal();
    const auto axes = patch.plane.dual_basis(normal);
    const auto covered = [&](const float3 outward) {
        const auto met = [&](const float2 step) {
            const Ray ray = world_ray(camera, pixel + step);
            const float cosine = metal::dot(ray.direction, outward);
            const float reach = metal::dot(patch.point - ray.origin, outward) / metal::copysign(metal::max(metal::abs(cosine), Mirror_lobe::narrowest), cosine);
            return ray.origin + reach * ray.direction;
        };
        const float3 middle = met(float2(0.0F));
        return metal::float2x2((met(float2(1.0F, 0.0F)) - middle) * axes, (met(float2(0.0F, 1.0F)) - middle) * axes);
    };
    const metal::float2x2 facet = covered(patch.plane.outward);
    const auto leveled = [&] {
        const metal::float2x2 whole = covered(normal);
        const float share = metal::saturate(metal::max(metal::length(whole[0]), metal::length(whole[1])) / patch.grain - 1.0F);
        return share * whole + (1.0F - share) * facet;
    };
    return patch.grain > 0.0F ? leveled() : facet;
}

// --- [TRIANGLES]

auto triangle_corner(const device material_part& part, const uint primitive, const uint corner) -> const device material_vertex& {
    const uint at = 3U * primitive + corner;
    return part.vertices[part.indices != nullptr ? part.indices[at] : at];
}

auto triangle_place(const device material_part& part, const uint primitive, const float2 share) -> float2 {
    const auto corner = [&](const uint at) { return float2(triangle_corner(part, primitive, at).place); };
    return corner(0U) + share.x * (corner(1U) - corner(0U)) + share.y * (corner(2U) - corner(0U));
}

// --- [RELIEF]

struct Shell {
    metal::float3x3 points MEANING("First corner, then the way from it to the second and to the third");
    metal::float3x3 outward MEANING("Way out for one meter of height at the first corner, then its change to the second and to the third");
    metal::float3x2 places;
    float3 rise;
    material_rim rim;

    [[gnu::always_inline]] static auto of(const device material_part& part, const uint primitive) -> Shell {
        const device material_vertex& first = triangle_corner(part, primitive, 0U);
        const device material_vertex& second = triangle_corner(part, primitive, 1U);
        const device material_vertex& third = triangle_corner(part, primitive, 2U);
        const auto changes = [&](const auto read) { return metal::float3x3(read(first), read(second) - read(first), read(third) - read(first)); };
        const auto ended = [&]() -> material_rim { return part.rims[primitive]; };
        const float2 place(first.place);
        return {
            changes([](const device material_vertex& at) { return float3(at.position); }),
            changes([](const device material_vertex& at) { return float3(at.outward); }),
            metal::float3x2(place, float2(second.place) - place, float2(third.place) - place),
            float3(first.rise, second.rise - first.rise, third.rise - first.rise),
            part.rims != nullptr ? ended() : material_rim{{}, material_rim_flags_joined}
        };
    }

    auto is_bent() const -> bool { return metal::length_squared(outward[1]) + metal::length_squared(outward[2]) > 0.0F; }

    auto facing(const float2 share) const -> float3 { return outward * float3(1.0F, share); }

    auto place(const float2 share) const -> float2 { return places * float3(1.0F, share); }

    auto risen(const float2 share) const -> float { return metal::dot(rise, float3(1.0F, share)); }

    auto placed(const float3 at) const -> float3 { return points * float3(1.0F, at.xy) + at.z * facing(at.xy); }

    auto located(const float3 point) const -> float3 {
        const float3 from = point - points[0];
        return fold(Steps<3U>(is_bent() ? 3U : 1U), float3(0.0F), [&](const uint, const float3 held) {
            const float3 second = points[1] + held.z * outward[1];
            const float3 third = points[2] + held.z * outward[2];
            const float3 aside = metal::cross(third, outward[0]);
            return float3(metal::dot(from, aside), metal::dot(second, metal::cross(from, outward[0])), metal::dot(second, metal::cross(third, from))) / metal::dot(second, aside);
        });
    }

    auto corner(const uint index, const float height) const -> float3 {
        const float2 share(float(index == 1U), float(index == 2U));
        return points * float3(1.0F, share + height * float2(rim.lean[index])) + height * facing(share);
    }

    auto heights(const device material_part& part) const -> float2 {
        const float3 share(rise.x, rise.x + rise.y, rise.x + rise.z);
        const float3 least = part.heights.x * share;
        const float3 most = part.heights.y * share;
        return float2(metal::min3(least.x, least.y, least.z) - part.margin, metal::max3(most.x, most.y, most.z) + part.margin);
    }

    auto bounds(const float2 heights) const -> metal::float2x3 {
        return fold(Steps<6U>(), metal::float2x3(float3(INFINITY), float3(-INFINITY)), [&](const uint at, const metal::float2x3 held) {
            const float3 point = corner(at % 3U, at < 3U ? heights.x : heights.y);
            return metal::float2x3(metal::min(held[0], point), metal::max(held[1], point));
        });
    }

    auto is_joined(const uint side) const -> bool { return ((uint(rim.flags) >> (side - 1U)) & 1U) != 0U; }

    MEANING("Whether nothing goes on past an edge, so that a body shows its cut there") auto is_rim(const uint side) const -> bool {
        const float2 reached = metal::abs(float2(rim.lean[side % 3U])) + metal::abs(float2(rim.lean[(side + 1U) % 3U]));
        return !is_joined(side) && reached.x + reached.y == 0.0F;
    }

    auto sides(const float3 at) const -> float3 {
        const float2 first = at.z * float2(rim.lean[0]);
        const float2 second = float2(1.0F, 0.0F) + at.z * float2(rim.lean[1]);
        const float2 third = float2(0.0F, 1.0F) + at.z * float2(rim.lean[2]);
        return float3(wedge(third - second, at.xy - second), wedge(first - third, at.xy - third), wedge(second - first, at.xy - first));
    }
};

auto relief_pitch(const device material_part& part) -> float2 { return float2(texture_extent(part.rows)) / float2(part.extent); }

auto relief_cell(const device material_part& part, const float2 cell, const uint layer) -> float4 {
    constexpr metal::sampler tiled(metal::filter::linear, metal::address::repeat);
    return part.rows.gather(tiled, (cell + 1.0F) / float2(texture_extent(part.rows)), material_row_slice(part.varying, layer == support ? relief_row : sheet_row), int2(0), metal::component::x);
}

MEANING("Height between four texels, then its rise per texel right and down") auto relief_sample(const float4 values, const float2 share) -> float3 {
    const float2 rows = metal::mix(values.wx, values.zy, share.x);
    return float3(metal::mix(rows.x, rows.y, share.y), metal::mix(values.z - values.w, values.y - values.x, share.y), rows.y - rows.x);
}

auto relief_at(const device material_part& part, const float2 at, const uint layer) -> float3 {
    constexpr metal::sampler tiled(metal::filter::linear, metal::address::repeat);
    const float2 cell = metal::floor(at);
    const float2 middle = (cell + 1.0F) / float2(texture_extent(part.rows));
    const uint slice = material_row_slice(part.varying, sheet_row);
    const auto front = [&] { return relief_cell(part, cell, layer); };
    const auto sampled = [&](const float4 values) { return relief_sample(values, at - cell); };
    const auto covered = [&] {
        const float4 areas = part.rows.gather(tiled, middle, slice, int2(0), metal::component::z);
        const float3 total = sampled(areas);
        const auto surface = [&] {
            const float4 held = layer == sheet_back ? part.rows.gather(tiled, middle, slice, int2(0), metal::component::y) : front();
            const float3 sum = sampled(areas * held);
            const float inverse = safe_div(1.0F, total.x);
            const float height = sum.x * inverse;
            return float3(height, (sum.yz - height * total.yz) * inverse);
        };
        return layer == sheet_rim ? total : surface();
    };
    return layer == support ? sampled(front()) : covered();
}

auto relief_gap(const device material_part& part, const float4 point, const uint layer) -> float {
    const float read = relief_at(part, point.xy, layer).x;
    return layer == sheet_rim ? 0.5F - read : point.z - point.w * read;
}

auto shell_path(const thread Shell& shell, const float2 heights, const float3 origin, const float3 direction, const Ray_interval reach) -> Shell_path {
    const auto located = [&](const float distance) { return shell.located(origin + distance * direction); };
    const metal::float2x3 bounds = shell.bounds(heights);
    const float3 spare = 0x1p-10F * (bounds[1] - bounds[0]);
    const Ray_interval box = box_interval(origin, direction, bounds[0] - spare, bounds[1] + spare);
    const float3 normal = metal::cross(shell.points[1], shell.points[2]);
    const float3 rising = normal * metal::float3x3(shell.outward[0], shell.outward[0] + shell.outward[1], shell.outward[0] + shell.outward[2]);
    const float3 low = metal::min(heights.x * rising, heights.y * rising);
    const float3 high = metal::max(heights.x * rising, heights.y * rising);
    const float rate = metal::dot(normal, direction);
    const float2 levels =
        (float2(metal::min3(low.x, low.y, low.z), metal::max3(high.x, high.y, high.z)) - metal::dot(normal, origin - shell.points[0])) / metal::copysign(metal::max(metal::abs(rate), FLT_MIN), rate);
    const Ray_interval whole{metal::max3(box.first, reach.first, metal::min(levels.x, levels.y)), metal::min3(box.last, reach.last, metal::max(levels.x, levels.y))};
    const auto clipped = [&](const uint, const thread Shell_path& held) {
        const float3 entry = shell.sides(held.first);
        const float3 exit = shell.sides(held.last);
        const float2 deep(held.first.z - heights.x, heights.y - held.first.z);
        const float2 deeper(held.last.z - heights.x, heights.y - held.last.z);
        const float3 across = entry / (entry - exit);
        const float2 along = deep / (deep - deeper);
        const float3 entered = metal::select(float3(0.0F), across, entry < 0.0F);
        const float3 left = metal::select(float3(1.0F), across, exit < 0.0F);
        const float2 sunk = metal::select(float2(0.0F), along, deep < 0.0F);
        const float2 risen = metal::select(float2(1.0F), along, deeper < 0.0F);
        const float aside = metal::max3(entered.x, entered.y, entered.z);
        const float opens = metal::max3(aside, sunk.x, sunk.y);
        const float ends = metal::min3(metal::min3(left.x, left.y, left.z), risen.x, risen.y);
        const bool crosses = opens <= ends && !metal::any(entry < 0.0F && exit < 0.0F) && !metal::any(deep < 0.0F && deeper < 0.0F);
        const float beside = metal::min3(left.x, left.y, left.z);
        const uint in = opens <= 0.0F ? held.sides.x : aside < opens ? 0U : uint(highest_lane(entered)) + 1U;
        const uint out = ends >= 1.0F ? held.sides.y : beside > ends ? 0U : uint(highest_lane(-left)) + 1U;
        const float length = held.span.last - held.span.first;
        const Ray_interval span{held.span.first + opens * length, held.span.first + ends * length};
        return crosses ? Shell_path{span, located(span.first), located(span.last), uint2(in, out)} : Shell_path{};
    };
    const auto entered = [&] {
        return fold(Steps<3U>(shell.is_bent() ? 3U : 1U), Shell_path{whole, located(whole.first), located(whole.last)}, clipped, [](const thread Shell_path& held) { return !held.missed(); });
    };
    return whole.first < whole.last ? entered() : Shell_path{};
}

auto level_crossing(const float4 start, const float4 way, const float from, const float length, const float sense) -> Crossing<Relief_read> {
    const float distance = safe_div(-start.z, way.z, INFINITY);
    return {distance, distance, {}, distance >= from && distance <= length && sense * way.z < 0.0F};
}

auto relief_crossing(const device material_part& part, const uint layer, const float4 start, const float4 way, const float from, const float length, const float sense, const bool shadow)
    -> Crossing<Relief_read> {
    const uint2 size = texture_extent(part.rows);
    const float2 nudge = metal::copysign(metal::max(float2(0x1p-9F), 0x1p-21F * metal::max(metal::abs(start.xy), metal::abs(start.xy + length * way.xy))), way.xy);
    const uint coarsest = part.ranges.get_num_mip_levels();
    const float2 spread = (length - from) * metal::abs(way.xy);
    const uint opening = metal::min(uint(metal::ceil(metal::log2(metal::max3(spread.x, spread.y, 1.0F)))), coarsest);
    const auto ahead = [&](const float distance) { return start.xy + distance * way.xy + nudge; };
    const auto gap = [&](const float distance, const Relief_read held) {
        const float4 point = start + distance * way;
        const uint coarser = metal::min(held.level + 1U, coarsest);
        const float share = metal::ldexp(1.0F, -int(coarser));
        const bool leaves = metal::any(metal::floor(share * ahead(distance)) != metal::floor(share * ahead(held.at)));
        return Relief_read{held.level > 0U ? 1.0F : sense * relief_gap(part, point, layer), distance, leaves ? coarser : held.level};
    };
    const auto next = [&](const uint, const Crossing<Relief_read> held) {
        const uint level = held.read.level;
        const float4 point = start + held.at * way;
        const float2 place = ahead(held.at);
        const float2 tile = metal::floor(place / float2(size)) * float2(size);
        const graphics::viewport::Mip_grid grid{size, level};
        const uint2 cell = grid.cell(metal::min(uint2(metal::max(place - tile, 0.0F)), size - 1U));
        const float2 walls = safe_div(tile + grid.walls(cell, way.xy >= 0.0F) - start.xy, way.xy, float2(INFINITY));
        const float leaves = metal::max(metal::min3(walls.x, walls.y, length), metal::nextafter(held.at, INFINITY));
        const auto clears = [&] {
            const float4 beyond = start + leaves * way;
            const float4 bounds = part.ranges.read(cell, level - 1U);
            const float4 tops = sense * bounds.xyxy * float4(point.ww, beyond.ww);
            return layer == sheet_rim ? (sense > 0.0F ? bounds.w < 0.5F : bounds.z > 0.5F)
                                      : metal::min(sense * point.z, sense * beyond.z) > metal::max(metal::max(tops.x, tops.y), metal::max(tops.z, tops.w));
        };
        return level == 0U || clears() ? leaves : held.at;
    };
    const auto found = relief_contact<0U>(Steps<relief_most_steps>(), from, length, opening, next, gap);
    const auto refined = [&] {
        const float2 first = start.xy + found.before * way.xy;
        const float2 last = start.xy + found.at * way.xy;
        const float2 cell = metal::floor(metal::min(first, last));
        const bool local = layer == support && metal::all(metal::max(first, last) <= cell + 1.0F);
        const float4 heights = local ? relief_cell(part, cell, support) : float4(0.0F);
        const auto before = [&](const float distance) {
            const float4 point = start + distance * way;
            const float left = local ? point.z - point.w * relief_sample(heights, point.xy - cell).x : relief_gap(part, point, layer);
            return sense * left >= 0.0F;
        };
        const auto contact = bisected<12U>(Bisection<float>{found.before, found.at}, before);
        return Crossing<Relief_read>{contact.before, contact.after, found.read, true};
    };
    const bool blocked = layer == support && !found.met && found.at < length;
    return blocked ? Crossing<Relief_read>{found.at, found.at, found.read, true} : found.met && !(shadow && layer == support) ? refined() : found;
}

template <typename Stops>
[[gnu::always_inline]] auto relief_met(
    const device material_part& part, const uint primitive, const float3 origin, const float3 direction, const Ray_interval reach, const bool beneath, const bool shadow, const Stops stops) -> Hit {
    struct Walk {
        uint piece;
        float from;
        float sense;
        Hit found;
    };

    const Shell shell = Shell::of(part, primitive);
    const float2 heights = shell.heights(part);
    const Shell_path path = shell_path(shell, heights, origin, direction, reach);
    const bool suspended = !metal::is_null_texture(part.ranges) && (part.varying >> sheet_row & 1UL) != 0UL && metal::any(shell.rise > 0.0F);
    const auto met = [&](const uint layer) {
        const bool level = !suspended && (metal::is_null_texture(part.ranges) || heights.y - heights.x <= 2.0F * part.margin);
        const float2 pitch = level ? float2(0.0F) : relief_pitch(part);
        const float2 tile = metal::floor(shell.place(path.first.xy) / float2(part.extent)) * float2(part.extent);
        const auto located = [&](const float distance) { return shell.located(origin + distance * direction); };
        const auto mapped = [&](const float3 at) {
            const float risen = shell.risen(at.xy);
            return float4((shell.place(at.xy) - tile) * pitch - 0.5F, at.z - float(level) * risen * part.heights.x, risen * part.depth);
        };
        const float4 first = mapped(path.first);
        const float length = path.span.last - path.span.first;
        const auto strayed = [&] {
            const float4 bow = metal::abs(mapped(located(path.span.first + 0.5F * length)) - 0.5F * (first + mapped(path.last)));
            return metal::max3(bow.x, bow.y, bow.z * metal::max(pitch.x, pitch.y));
        };
        const uint pieces = 1U + (shell.is_bent() ? uint(metal::min(metal::sqrt(8.0F * strayed()), float(relief_most_pieces - 1U))) : 0U);
        const auto edge = [&](const uint piece) { return length * float(piece) / float(pieces); };
        const auto walked = [&](const uint, const thread Walk& held) {
            const float before = edge(held.piece);
            const float run = metal::max(edge(held.piece + 1U) - before, FLT_MIN);
            const float4 start = mapped(located(path.span.first + before));
            const float4 way = (mapped(located(path.span.first + before + run)) - start) / run;
            const float from = metal::max(held.from - before, 0.0F);
            const Crossing<Relief_read> crossing = level ? level_crossing(start, way, from, run, held.sense) : relief_crossing(part, layer, start, way, from, run, held.sense, shadow);
            const auto reached = [&] {
                const float distance = path.span.first + before + crossing.before;
                const Hit found{.distance = distance, .primitive = primitive, .at = located(distance), .side = layer, .raised = true};
                const auto present_sheet = [&] {
                    const float4 point = mapped(found.at);
                    return layer == sheet_rim ? relief_gap(part, point, sheet_face) <= 0.0F && relief_gap(part, point, sheet_back) >= 0.0F : relief_gap(part, point, sheet_rim) <= 0.0F;
                };
                const bool blocked = layer == support ? stops(found) : present_sheet();
                return blocked ? Walk{pieces, length, held.sense, found} : Walk{held.piece, before + crossing.at, -held.sense, Hit{}};
            };
            return crossing.met ? reached() : Walk{held.piece + 1U, before + run, held.sense, Hit{}};
        };
        const auto gap = [&](const float4 at) { return relief_gap(part, at, layer); };
        const auto cut = [&](const float distance, const float3 at, const uint side) { return Hit{.distance = distance, .primitive = primitive, .at = at, .side = side, .raised = true}; };
        const bool solid = layer == support && !level && (part.flags & material_part_flags_sheet) == 0U;
        const float above = level ? first.z : gap(first);
        const uint in = layer == support && !level && above < 0.0F && !beneath ? path.sides.x : 0U;
        const bool opens = in > 0U && ((solid && !shell.is_joined(in)) || path.last.z < path.first.z);
        const auto open = [&] {
            return fold(Steps<relief_most_walks>(), Walk{0U, 0.0F, metal::select(1.0F, -1.0F, above < 0.0F), Hit{}}, walked, [&](const thread Walk& held) {
                return held.found.missed() && held.piece < pieces;
            });
        };
        const auto closed = [&](const thread Walk& held) {
            const uint out = path.sides.y;
            const bool ends = held.found.missed() && solid && held.sense < 0.0F && out > 0U && shell.is_rim(out) && gap(mapped(path.last)) < 0.0F;
            const Hit exit = cut(path.span.last, path.last, out);
            return ends && stops(exit) ? exit : held.found;
        };
        const Hit entry = cut(path.span.first, path.first, in);
        return opens && stops(entry) ? entry : closed(open());
    };
    const auto nearest = [&] {
        return fold(Steps<3U>(suspended ? 3U : 0U), met(support), [&](const uint index, const thread Hit& prior) {
            const Hit found = met(sheet_face + index);
            return found.distance < prior.distance ? found : prior;
        });
    };
    return path.missed() ? Hit{} : nearest();
}

// --- [PATCHES]

auto triangle_patch(const device material_shape_instance& shape, const device material_part& part, const thread Hit& hit) -> Patch {
    const Shell shell = Shell::of(part, hit.primitive);
    const metal::float3x3 axes = transform(shape.frame.axes);
    const float2 share = hit.at.xy;
    const uint layer = hit.side >= sheet_face ? hit.side : support;
    const float rise = shell.risen(share);
    const bool raised = hit.raised && part.heights.y > part.heights.x && rise > 0.0F && (hit.side == 0U || layer != support);
    const float2 place = shell.place(share);
    const auto measured = [&] { return relief_at(part, metal::fract(place / float2(part.extent)) * float2(texture_extent(part.rows)) - 0.5F, layer); };
    const float3 relief = raised ? measured() : float3(0.0F);
    const float height = raised && layer != sheet_rim ? rise * part.depth * relief.x : hit.at.z;
    const float3 local = shell.placed(float3(share, height));
    const float3 outward = safe_normalize(axes * shell.facing(share));
    const float3 second = axes * (shell.points[1] + height * shell.outward[1]);
    const float3 third = axes * (shell.points[2] + height * shell.outward[2]);
    const float2 right = shell.places[1];
    const float2 down = shell.places[2];
    const bool plain = (hit.side > 0U && layer == support) || (shell.rim.flags & material_rim_flags_plain) != 0U;
    const float inverse = float(!plain) * safe_div(1.0F, wedge(right, down));
    const auto leveled = [&](const float3 tangent) { return tangent - metal::dot(tangent, outward) * outward; };
    const auto corner = [&](const uint index) { return axes * shell.corner(index % 3U, 0.0F); };
    const Tangent_plane smooth{leveled((second * down.y - third * right.y) * inverse), leveled((third * right.x - second * down.x) * inverse), outward};
    const auto relieved = [&] {
        const float2 slope = part.depth * relief_pitch(part) * relief.yz;
        return layer == sheet_rim ? safe_normalize(-(smooth.dual_basis(outward) * slope)) : (layer == sheet_back ? -1.0F : 1.0F) * smooth.tilted(rise * slope);
    };
    const auto cut = [&] {
        const float3 normal = safe_normalize(metal::cross(corner(hit.side + 1U) - corner(hit.side), outward));
        return metal::copysign(1.0F, metal::dot(normal, corner(hit.side) - corner(hit.side + 2U))) * normal;
    };
    const auto face = [&] { return shape.outward * safe_normalize(metal::cross(axes * shell.points[1], axes * shell.points[2])); };
    const auto reach = [&](const uint index) { return metal::length(corner(index) + float3(shape.frame.origin)); };
    const auto grain = [&] {
        const float2 pitch = relief_pitch(part);
        return 1.0F / metal::min(pitch.x, pitch.y);
    };
    const float3 facing = hit.side > 0U && layer == support ? cut() : raised ? relieved() : face();
    const auto detached = [&] {
        const auto axes_on_face = basis(facing);
        return Tangent_plane{axes_on_face[0], -axes_on_face[1], facing};
    };
    return {
        .plane = layer == support ? Tangent_plane{smooth.across, smooth.down, facing} : detached(),
        .point = axes * local + float3(shape.frame.origin),
        .local = local,
        .place = place,
        .extent = metal::max3(reach(0U), reach(1U), reach(2U)),
        .sheet = layer,
        .grain = raised ? grain() : 0.0F,
    };
}

// --- [STRANDS]

auto strand_depth(const device material_strand_grid& grid, const float3 position) -> metal::float3x3 {
    const uint3 last = uint3(grid.columns, grid.rows, grid.layers) - 1U;
    const float3 place = metal::clamp((position - float3(grid.origin)) / grid.pitch - 0.5F, float3(0.0F), float3(last));
    const float3 share = metal::fract(place);
    return fold(Steps<8U>(), metal::float3x3(0.0F), [&](const uint corner, const metal::float3x3 sum) {
        const uint3 step = (uint3(corner) >> uint3(0U, 1U, 2U)) & 1U;
        const uint3 at = metal::min(uint3(place) + step, last);
        const float3 weight = metal::select(1.0F - share, share, step != 0U);
        return sum + (weight.x * weight.y * weight.z) * transform(grid.depths[at.x + grid.columns * (at.y + grid.rows * at.z)]);
    });
}

auto strand_patch(const device material_shape_instance& shape, const device material_part& part, const uint segment, const float share, const float3 hit) -> Patch {
    const device material_strand_point* const control = part.strands->points + part.indices[segment];
    const auto along = [&](const auto of) { return metal::catmull_rom(share, of(control[0]), of(control[1]), of(control[2]), of(control[3])); };
    const auto position = [](const device material_strand_point& at) { return float3(at.position); };
    const float3 leaning = metal::catmull_rom_derivative(share, position(control[0]), position(control[1]), position(control[2]), position(control[3]));
    const float3 axis = safe_normalize(shape.frame.turned(leaning));
    const float3 local = along(position);
    const float3 center = shape.frame.placed(local);
    const float radius = along([](const device material_strand_point& at) { return at.radius; });
    const float3 radial = hit - center;
    const float along_side = float(share > 0.0F && share < 1.0F);
    const metal::float3x3 frame = basis(radial - along_side * metal::dot(radial, axis) * axis, axis);
    return {
        .plane = {frame[0], -frame[1], frame[2]},
        .point = center + radius * frame[2],
        .local = local,
        .place = along([](const device material_strand_point& at) { return float2(at.place); }),
        .extent = metal::length(center) + radius,
        .radius = radius,
    };
}

// --- [ROWS]

auto row_at(const device material_part& part, const float2 place, const uint row) -> float4 {
    constexpr metal::sampler tiled(metal::filter::linear, metal::address::repeat);
    const uint slice = material_row_slice(part.varying, row);
    return (part.varying >> row & 1UL) != 0UL ? part.rows.sample(tiled, place / float2(part.extent), slice, metal::level(0.0F)) : reinterpret_cast<const device float4*>(&part.uniform_texel)[row];
}

auto texel_weights(const device material_part& part, const float2 uv) -> float4 {
    const float2 t = metal::fract(uv * float2(texture_extent(part.rows)) - 0.5F);
    return float4(1.0F - t.x, t.xx, 1.0F - t.x) * float4(t.yy, 1.0F - t.yy);
}

auto filter_slope_covariance(const device material_part& part, const float2 place, const uint row, const float2 mean) -> float3 {
    constexpr metal::sampler tiled(metal::filter::linear, metal::address::repeat);
    const auto gathered = [&] {
        const uint slice = material_row_slice(part.varying, row);
        const float2 uv = place / float2(part.extent);
        const float4 weight = texel_weights(part, uv);
        const float4 x = part.rows.gather(tiled, uv, slice, int2(0), metal::component::y) - mean.x;
        const float4 y = part.rows.gather(tiled, uv, slice, int2(0), metal::component::z) - mean.y;
        const float xx = metal::dot(weight, x * x);
        const float yy = metal::dot(weight, y * y);
        return float3(xx + yy, xx - yy, 2.0F * metal::dot(weight, x * y));
    };
    return (part.varying >> row & 1UL) != 0UL ? gathered() : float3(0.0F);
}

[[gnu::noinline]] auto relief_transmission(const device material_part& part, const Patch& patch, const metal::float2x2 footprint, constant shading_light* lights, const uint count)
    -> metal::array<float, material_shaded_lamps> {
    const float2 pitch = relief_pitch(part);
    const float pixel = metal::max(metal::length(footprint[0] * pitch), metal::length(footprint[1] * pitch));
    const float3 outward = patch.plane.geometric_normal();
    const auto dual = patch.plane.dual_basis(outward);
    const auto height = [&](const float2 offset) { return part.depth * row_at(part, patch.place + offset / pitch, relief_row).x; };
    const Relief_profile profile{metal::float2x3(pitch.x * dual[0], pitch.y * dual[1]), outward, pixel, relief_mean(height, float2(0.0F), pixel), part.heights.y};
    const auto source = [&](const uint index) { return graphics::shading::Light{lights[index]}; };
    return profile.transmission(Steps<material_shaded_lamps>(count), patch.point, source, height);
}

auto flakes_at(const device material_part& part, const float2 place) -> Flakes {
    const float4 fine = row_at(part, place, material_property_glint_density / 4U);
    const float4 coarse = row_at(part, place, material_property_coarse_glint_density / 4U);
    return {float2(fine.x, coarse.x), float2(fine.y, coarse.y), coarse.z};
}

template <uint... Property>
constexpr auto rows_of(const metal::integer_sequence<uint, Property...>) -> ulong {
    return (... | (1UL << (Property / 4U)));
}

constexpr constant ulong top_rows = rows_of(metal::integer_sequence<uint,
    material_property_coat,
    material_property_coat_roughness,
    material_property_coat_darkening,
    material_property_fuzz,
    material_property_fuzz_lean,
    material_property_coat_height>{});

template <uint... Row>
[[gnu::always_inline]] auto texel_at(const device material_part& part, const float2 body, const float2 top, metal::integer_sequence<uint, Row...>) -> material_texel {
    const metal::array<float4, material_texel_rows> rows{{row_at(part, (top_rows >> Row & 1UL) != 0UL ? top : body, Row)...}};
    const auto& texel = reinterpret_cast<const thread material_texel&>(rows);
    const float3 base = filter_slope_covariance(part, body, material_property_slope / 4U, texel.slope);
    const float3 coat = filter_slope_covariance(part, top, material_property_coat_slope / 4U, texel.coat_slope);
    const auto covariance = [&](const float2 place) { return row_at(part, place, material_property_slope_covariance / 4U); };
    return with<&material_texel::slope_variance, &material_texel::coat_slope_variance, &material_texel::slope_covariance, &material_texel::coat_slope_covariance>(
        texel, texel.slope_variance + base.x, texel.coat_slope_variance + coat.x, covariance(body).xy + base.yz, covariance(top).zw + coat.yz);
}

auto body_place(const device material_part& part, const Tangent_plane plane, const float3 toward, const float2 place) -> float2 {
    const auto row = [&](const float2 at, const uint property) { return row_at(part, at, property / 4U); };
    const auto value = [&](const float2 at, const uint property) { return row(at, property)[property % 4U]; };
    const float covered = part.varying != 0UL && metal::any(toward != 0.0F) ? row(place, material_property_coat).a : 0.0F;
    const auto refracted = [&] {
        const float4 top = row(place, material_property_coat_height);
        const float2 shift = part.depth * covered * plane.turned(toward).shift(part.depth * top.yz, toward, value(place, material_property_coat_ior));
        const auto beneath = [&](const float2 at) { return metal::fdim(top.x, value(at, material_property_height)); };
        return place + shift * beneath(place + shift * beneath(place));
    };
    const auto shown = [&] {
        return !plane.is_behind(toward)
               || graphics::shading::is_opaque(row(place, material_property_transmission).a, row(place, material_property_conductor).a, value(place, material_property_geometry_thin_walled));
    };
    return covered > 0.0F && shown() ? refracted() : place;
}

// --- [SURFACES]

struct Relief_wall {
    float2 place;
    float2 slope;
    float4 sky;
};

[[gnu::noinline]] auto relief_wall(const device material_part& part, const float2 place, const float share) -> Relief_wall {
    const float2 pitch = relief_pitch(part);
    const auto height = [&](const int2 step) { return row_at(part, place + float2(step) / pitch, relief_row).x; };
    const float2 rise = height_slope([&](const int2 step) {
        const int2 along(-step.y, step.x);
        return 0.25F * (height(step - along) + 2.0F * height(step) + height(step + along));
    });
    const float2 uphill = safe_normalize(rise);
    const float2 along = float2(-uphill.y, uphill.x) / pitch;
    const auto sky = [&](const float2 at) { return row_at(part, at, material_property_sky / 4U); };
    return {place + share * uphill / pitch, pitch * rise, 0.25F * (sky(place - along) + 2.0F * sky(place) + sky(place + along))};
}

template <uint Rows = shaded_rows>
[[gnu::always_inline]] auto make_shading_point(const device material_part& part, const Patch patch, const float3 toward, const bool traced = true) -> Shading_point {
    const float share = patch.wall();
    const Relief_wall wall = share > 0.0F ? relief_wall(part, patch.place, share) : Relief_wall{patch.place, {}, {}};
    const float2 body = body_place(part, patch.plane, toward, wall.place);
    const material_texel read = texel_at(part, body, wall.place, metal::make_integer_sequence<uint, Rows>{});
    const auto side = [&]() __attribute__((always_inline)) {
        const auto slope = [&](const float2 held) { return metal::mix(held, wall.slope, share); };
        return with<&material_texel::slope, &material_texel::coat_slope, &material_texel::spread_slope, &material_texel::sky, &material_texel::visibility>(
            read, slope(read.slope), slope(read.coat_slope), slope(read.spread_slope), metal::mix(float3(read.sky), wall.sky.xyz, share), metal::mix(read.visibility, wall.sky.w, share));
    };
    const material_texel texel = share > 0.0F ? side() : read;
    const auto parted = [&]() __attribute__((always_inline)) {
        const float4 met = row_at(part, patch.place, material_property_wall / 4U);
        const float4 reach = row_at(part, patch.place, material_property_wall_depth / 4U);
        const float4 other = row_at(part, patch.place, material_property_second_wall / 4U);
        const float4 extent = row_at(part, patch.place, material_property_second_wall_depth / 4U);
        const float4 gap = row_at(part, patch.place, material_property_drop_slope / 4U);
        const auto liquid = [&] {
            const Tangent_plane plane = patch.plane.turned(toward);
            const bool behind = patch.plane.is_behind(toward);
            const float glass = behind ? metal::fdim(texel.surface.thickness, extent.w + gap.z) : gap.z;
            const float2 shift = glass * plane.shift(0.0F, toward, texel.surface.ior) + (behind ? 0.0F : extent.w) * plane.shift(0.0F, toward, 1.0F);
            return row_at(part, patch.place + shift, material_property_drop_slope / 4U);
        };
        const float4 wet = extent.w > 0.0F && metal::any(toward != 0.0F) ? liquid() : gap;
        const material_texel inside = with<&material_texel::second_wall,
            &material_texel::second_wall_lean,
            &material_texel::second_wall_roughness,
            &material_texel::second_wall_depth,
            &material_texel::second_wall_share,
            &material_texel::second_wall_from,
            &material_texel::cavity,
            &material_texel::drop_slope,
            &material_texel::front_glass,
            &material_texel::drop_index>(texel, packed_float2(other.xy), other.z, other.w, extent.x, extent.y, extent.z, extent.w, packed_float2(wet.xy), gap.z, wet.w);
        return with<&material_texel::wall, &material_texel::wall_lean, &material_texel::wall_roughness, &material_texel::wall_depth, &material_texel::wall_share, &material_texel::wall_from>(inside,
            packed_float2(met.xy),
            met[material_property_wall_lean % 4U],
            met[material_property_wall_roughness % 4U],
            reach[material_property_wall_depth % 4U],
            reach[material_property_wall_share % 4U],
            reach[material_property_wall_from % 4U]);
    };
    const bool walks = traced && ((part.flags & material_part_flags_sheet) == 0U || texel.surface.thickness <= 0.0F);
    const auto suspended = [&]() __attribute__((always_inline)) -> Shading_point {
        constexpr metal::sampler tiled(metal::filter::linear, metal::address::repeat);
        const float2 uv = patch.place / float2(part.extent);
        const float4 areas = texel_weights(part, uv) * part.rows.gather(tiled, uv, material_row_slice(part.varying, sheet_row), int2(0), metal::component::z);
        const float4 weight = areas * safe_div(1.0F, metal::dot(areas, float4(1.0F)));
        const auto colored = [&](const uint row) {
            const uint slice = material_row_slice(part.varying, row);
            const auto gathered = [&] {
                return float4(metal::dot(weight, part.rows.gather(tiled, uv, slice, int2(0), metal::component::x)),
                    metal::dot(weight, part.rows.gather(tiled, uv, slice, int2(0), metal::component::y)),
                    metal::dot(weight, part.rows.gather(tiled, uv, slice, int2(0), metal::component::z)),
                    metal::dot(weight, part.rows.gather(tiled, uv, slice, int2(0), metal::component::w)));
            };
            return (part.varying >> row & 1UL) != 0UL ? gathered() : row_at(part, patch.place, row);
        };
        const bool front = patch.sheet == sheet_face;
        const float4 tint = colored((front ? material_property_sheet_color : material_property_reverse_color) / 4U);
        const float4 optics = colored(material_property_sheet_ior / 4U);
        const float rough = front ? colored(sheet_row).w : optics.w;
        const auto face = with<&shading_surface_properties::conductor, &shading_surface_properties::ior>(dielectric_surface(tint.rgb, rough), tint, optics.z);
        const auto sheet = with<&material_texel::surface>(material_texel_unformed(), face);
        return {lit_surface(sheet, patch.plane, toward, {}, false, part.depth), patch};
    };
    return patch.sheet != support
               ? suspended()
               : Shading_point{
                     lit_surface(texel.surface.transmission.a > 0.0F ? parted() : texel, patch.plane, toward, {}, walks, part.depth), with<&Patch::place>(patch, share > 0.0F ? patch.place : body)
                 };
}

auto opening_at(const device material_tables& tables, const thread Hit& hit, const float3 direction, const float3 passed, const float exterior_ior, const uint draw, const bool shadows) -> Opening {
    const device material_shape_instance& shape = tables.instances[hit.instance];
    const device material_part& part = tables.parts[hit.part];
    const auto opacity = [&] { return row_at(part, triangle_place(part, hit.primitive, hit.at.xy), opacity_row)[opacity_lane]; };
    const auto pane = [&] {
        const float3 heading = safe_normalize(shape.frame.turned(direction));
        const Lit_surface at = make_shading_point(part, triangle_patch(shape, part, hit), -heading).texel;
        return metal::mix(float3(1.0F), at.is_clear_pane() ? at.passed(heading, exterior_ior) : float3(0.0F), at.surface.opacity);
    };
    const bool clear = (part.flags & material_part_flags_pane) != 0U;
    const float3 left = passed * (!shadows ? float3(1.0F) : clear ? pane() : float3(1.0F - opacity()));
    return {left, shadows ? !metal::any(left > 0.0F) : unit_draws(draw, hit.instance, hit.part, hit.primitive).x < opacity()};
}

[[gnu::always_inline]] auto flashing(const Flakes flakes, constant shading_camera_view& camera, const float2 pixel, const thread Shading_point& met) -> Shading_point {
    const float area = metal::length(metal::cross(met.patch.plane.across, met.patch.plane.down));
    const Glints glints{met.patch.place, pixel_footprint(camera, pixel, met.patch), flakes.thinned(area)};
    return with<&Shading_point::texel>(met, with<&Lit_surface::glints>(met.texel, glints));
}

[[gnu::always_inline]] auto shown_point(
    const Formed_rows formed, const device material_tables& tables, const uint index, constant shading_camera_view& camera, const uint2 pixel, const Patch patch, const float3 toward)
    -> Shading_point {
    const device material_part& part = tables.parts[index];
    const auto here = [&]() __attribute__((always_inline)) {
        const material_texel texel = formed.texel(part, pixel);
        const Tangent_plane plane = patch.grain > 0.0F ? with<&Tangent_plane::outward>(patch.plane, patch.plane.tilted(part.depth * float2(texel.coat_slope))) : patch.plane;
        return flashing(flakes_of(texel), camera, sample_position(pixel), {lit_surface(texel, plane, toward, {}, false, part.depth), patch});
    };
    const auto mapped = [&]() __attribute__((always_inline)) {
        const Shading_point met = make_shading_point<covariance_row>(part, patch, toward, false);
        return flashing(flakes_at(part, met.patch.place), camera, sample_position(pixel), met);
    };
    return patch.sheet != support ? make_shading_point(part, patch, toward, false) : formed.shows(pixel, index) && patch.wall() <= 0.0F ? here() : mapped();
}

// --- [SCATTERING]

auto fiber_at(const shading_surface_fiber optics, const Shading_point& at) -> Fiber { return Fiber::of(optics, at.texel.surface, at.patch.plane.across, at.texel.outward); }

[[gnu::always_inline]] auto fiber_passage(const Shading_point& at, const Shading_context& context) -> Shading_context {
    const auto spread = Microfacets{at.texel.base_slope_covariance}.tensor(at.texel.frame);
    return with<&Shading_context::variance>(context, context.variance + spread);
}

[[gnu::always_inline]] auto diffuse_exit_surface() -> shading_surface_properties { return with<&shading_surface_properties::specular>(dielectric_surface(float3(1.0F), 1.0F), float4(0.0F)); }

// --- [PATH_TRACING]

auto path_medium(const material_path& path) -> Medium<> { return {float3(path.absorption), float3(path.scattering)}; }

auto peak(const float3 light) -> float {
    const float3 magnitude = metal::abs(light);
    return metal::max3(magnitude.x, magnitude.y, magnitude.z);
}

auto survival(const float3 throughput, const uint steps) -> float {
    const float share = metal::min(peak(throughput), 1.0F);
    return metal::select(share, 1.0F, share > 0.0F && steps < certain_bounces);
}

auto pixel_key(constant material_path_view& view, const uint2 pixel) -> uint { return pcg(uint4(pixel, view.frame, view.seed)).x; }

auto draws(constant material_path_view& view, const uint2 pixel) {
    const Sample_sequence sequence = sample_sequence(pixel, view.frame, view.seed);
    return [=](const uint dimension) { return float4(sequence(0U, 2U * dimension).square, sequence(0U, 2U * dimension + 1U).square); };
}

auto camera_ray(constant material_path_view& view, const uint2 pixel) -> Ray {
    const float2 spread = view.centered != 0U ? float2(0.0F) : draws(view, pixel)(0U).xy - 0.5F;
    const float2 at = sample_position(pixel) + spread;
    const imaging_lens_focus focus = view.focus;
    const auto opened = [&] {
        const imaging_lens lens{.projection = view.view.camera.lens, .focus = focus};
        const float2 place = Sample_point{draws(view, pixel)(lens_draw).xy}.disc();
        return world_ray(view.view, at, 0.5F * focus.focal_length / focus.f_number * place, lens.sharp(at - float2(view.view.jitter)));
    };
    return focus.f_number > 0.0F ? opened() : world_ray(view.view, at);
}

template <bool Traces>
struct Scene {
    constant material_path_view* view;
    const device material_tables* tables;
    constant shading_light* lights;
    metal::raytracing::instance_acceleration_structure shapes;
    constant metal::raytracing::intersection_function_buffer_arguments* openings;
    constant uint* faces;

    // --- [RAYS]

    auto intersected(const float3 origin, const float3 direction, const float reach, thread Ray_payload& payload) const -> Hit {
        metal::raytracing::
            intersector<metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data, metal::raytracing::instancing>
                tracer;
        tracer.assume_geometry_type(metal::raytracing::geometry_type::triangle | metal::raytracing::geometry_type::bounding_box | metal::raytracing::geometry_type::curve);
        tracer.assume_curve_basis(metal::raytracing::curve_basis::catmull_rom);
        tracer.assume_curve_type(metal::raytracing::curve_type::round);
        tracer.accept_any_intersection(payload.shadows);
        const auto met = tracer.intersect({origin, direction, 0.0F, reach}, shapes, *openings, tables, payload);
        const bool strand = met.type == metal::raytracing::intersection_type::curve;
        const bool raised = met.type == metal::raytracing::intersection_type::bounding_box;
        const auto found = [&] {
            return Hit{
                .distance = met.distance,
                .instance = met.instance_id,
                .part = tables->instances[met.instance_id].first + met.geometry_id,
                .primitive = met.primitive_id,
                .at = raised   ? payload.met.xyz
                      : strand ? float3(met.curve_parameter, 0.0F, 0.0F)
                               : float3(met.triangle_barycentric_coord, 0.0F),
                .side = raised ? uint(payload.met.w) : 0U,
                .strand = strand,
                .raised = raised,
            };
        };
        return met.type == metal::raytracing::intersection_type::none ? Hit{} : found();
    }

    [[gnu::noinline]] auto face_met(const float3 origin, const float3 direction, const float reach, const bool beneath, const bool shadow) const -> Hit {
        const device material_shape_instance& shape = *tables->instances;
        const metal::float3x3 axes = transform(shape.frame.axes);
        const float3 from = (origin - float3(shape.frame.origin)) * axes;
        const float3 way = direction * axes;
        return fold(
            Steps<plane_most_faces>(*faces),
            Hit{},
            [&](const uint primitive, const thread Hit& held) {
                const Hit found = relief_met(tables->parts[shape.first], primitive, from, way, {0.0F, metal::min(held.distance, reach)}, beneath, shadow, [](const thread Hit&) { return true; });
                return found.missed() ? held : with<&Hit::part>(found, shape.first);
            },
            [&](const thread Hit& held) { return !shadow || held.missed(); });
    }

    auto met(const float3 origin, const float3 direction, const float reach, const uint key, const bool beneath = false) const -> Hit {
        if constexpr (Traces) {
            Ray_payload sight{float3(1.0F), float4(0.0F), view->exterior_ior, key, false, beneath};
            return intersected(origin, direction, reach, sight);
        } else {
            return face_met(origin, direction, reach, beneath, false);
        }
    }

    auto visible(const float3 origin, const float3 direction, const float reach, const bool beneath) const -> float3 {
        if constexpr (Traces) {
            Ray_payload shadow{float3(1.0F), float4(0.0F), view->exterior_ior, 0U, true, beneath};
            const bool open = intersected(origin, direction, reach, shadow).missed();
            return open ? shadow.passed : float3(0.0F);
        } else {
            return float3(float(face_met(origin, direction, reach, beneath, true).missed()));
        }
    }

    auto mirrored(const thread Shading_point& at, const float3 toward, const uint key) const -> float {
        const float3 direction = metal::reflect(toward, at.texel.frame[2]);
        return met(at.lifted(direction), direction, INFINITY, key, at.is_beneath(direction)).distance;
    }

    auto patch(const Hit hit, const float3 origin, const float3 direction) const -> Patch {
        const device material_shape_instance& shape = tables->instances[hit.instance];
        const device material_part& part = tables->parts[hit.part];
        return Traces && hit.strand ? strand_patch(shape, part, hit.primitive, hit.at.x, origin + hit.distance * direction) : triangle_patch(shape, part, hit);
    }

    template <uint Rows = shaded_rows>
    [[gnu::always_inline]] auto surface(const Hit hit, const float3 origin, const float3 direction, const float3 toward) const -> Shading_point {
        return make_shading_point<Rows>(tables->parts[hit.part], patch(hit, origin, direction), toward);
    }

    [[gnu::always_inline]] auto seen(const Hit hit, const float3 origin, const float3 direction) const -> Shading_point {
        return hit.missed() ? Shading_point{} : surface<covariance_row>(hit, origin, direction, -direction);
    }

    [[gnu::always_inline]] auto shown(const Ray ray, const Hit first, const thread Shading_point& front, const uint key) const -> Shown_surface {
        const auto beyond = [&](const uint, const thread Shown_surface& pane) __attribute__((always_inline)) {
            const float3 origin = pane.at.lifted(ray.direction);
            const Hit next = met(origin, ray.direction, INFINITY, key, pane.at.is_beneath(ray.direction));
            return Shown_surface{
                seen(next, origin, ray.direction), with<&Hit::distance>(next, pane.hit.distance + next.distance), pane.passed * pane.at.texel.passed(ray.direction, view->exterior_ior)
            };
        };
        return fold(Steps<clear_panes>(), Shown_surface{front, first, float3(1.0F)}, beyond, [](const thread Shown_surface& held) { return !held.hit.missed() && held.at.texel.is_clear_pane(); });
    }

    // --- [LIGHTS]

    auto lamps() const -> Lamps<> { return {lights, metal::min(view->light_count, uint(shading_most_lamps))}; }

    auto open(const float3 point, const Light_sample sky) const -> Light_sample {
        return with<&Light_sample::passed>(sky, Masks{view->masks, view->mask_count}.passed(point, float3(0.0F), sky.direction));
    }

    [[gnu::always_inline]] auto gained(const material_path path, const Seen_light light) const -> material_path {
        const float high = peak(light.radiance);
        const Seen_light kept = path.bounce > 0U && high > view->brightest ? light * float3(view->brightest / high) : light;
        return with<&material_path::radiance, &material_path::reflected>(path, float3(path.radiance) + kept.radiance, float3(path.reflected) + kept.mirrored);
    }

    auto lit(const Ray ray, const Shading_point& at, const Hit hit, const float opacity) const -> Seen_light {
        const bool opens = view->round == 0U;
        const auto shone = [&] {
            const uint before = view->round * material_shaded_lamps;
            const Scene_room room{view, at.patch.point};
            const uint count = metal::subsat(view->light_count, before);
            const bool raised = at.patch.grain > 0.0F && at.patch.sheet == support && count > 0U;
            const auto through = raised ? relief_transmission(tables->parts[hit.part], at.patch, at.texel.glints.footprint, lights + before, count) : metal::array<float, material_shaded_lamps>{};
            const Surroundings around{room, Lamps<material_shaded_lamps>{lights + before, count, raised ? &through[0] : nullptr}, at.patch.point};
            const auto strand = [&] {
                const device material_part& part = tables->parts[hit.part];
                const auto depth = strand_depth(*part.strands, at.patch.local);
                const auto axes = transform(tables->instances[hit.instance].frame.axes);
                const auto crossings = [&](const float3 toward) {
                    const float3 way = toward * axes;
                    const float crossed = metal::dot(way, depth[0] * way + depth[1] * way.yzx + depth[2]);
                    return at.texel.surface.opacity * metal::max(0.0F, expm1(crossed) - at.patch.radius / part.strands->pitch);
                };
                const Shading_context context = at.texel.context(-ray.direction, view->exterior_ior);
                return fiber_at(part.fiber, at).lit(fiber_passage(at, context), around, crossings);
            };
            const auto layers = [&] {
                const Lit_surface surface = opens ? at.texel : with<&Lit_surface::surface>(at.texel, with<&shading_surface_properties::emission>(at.texel.surface, float4(0.0F)));
                return surface.lit(around, -ray.direction, view->exterior_ior, view->white_luminance);
            };
            return (Traces && at.is_strand() ? strand() : layers()) * float3(opacity);
        };
        const auto beyond = [&] {
            const float3 glare = lamps().balanced(ray.origin, ray.direction, float2(0.0F, INFINITY), INFINITY, 0.0F, true, [](const float) { return float3(1.0F); });
            return Environment{metal::is_null_texture(view->background.radiance) ? view->environment : view->background}.radiance(ray.direction) + glare;
        };
        const Seen_light behind{(1.0F - opacity) * (opens && opacity < 1.0F ? beyond() : float3(0.0F)), float3(0.0F)};
        return opacity > 0.0F ? behind + shone() : behind;
    }

    template <typename Response, typename... Source>
    auto illuminated(const thread Scattering_response<Response>& lit, const thread Shading_point& at, const material_path& path, const thread Source&... sources) const -> Seen_light {
        const auto shone = [&](const thread Lit_sample& source) -> Seen_light {
            const Light_sample light = source.light;
            const thread shading_surface_properties& surface = at.texel.surface;
            const auto seen = [&]() -> Seen_light {
                const Bsdf_value scattered = lit.scattered(light.direction);
                const float3 passed = float3(path.throughput) * path_medium(at.surrounded(path, light.direction)).transmission(light.distance) * light.passed;
                const float3 share = passed / (scattered.density + light.density);
                const auto glow = [&] {
                    const Exciting_light exciting{light.direction, passed / light.density, source.lamp};
                    return lit.glowing(exciting);
                };
                const float3 scattering = source.lamp.lit(share * (scattered.value - scattered.mirrored), surface.metamerism);
                const float3 mirroring = source.sky && path.density == INFINITY && !metal::is_null_texture(view->reflection.radiance)
                                             ? Environment{view->reflection}.radiance(light.direction) * share * scattered.mirrored
                                             : source.lamp.lit(share * scattered.mirrored, float4(0.0F));
                const Seen_light found{scattering + mirroring + (surface.fluorescence.a > 0.0F ? glow() : float3(0.0F)), mirroring};
                const auto reaching = [&] { return found * visible(at.lifted(light.direction), light.direction, light.distance * (1.0F - 0x1p-10F), at.is_beneath(light.direction)); };
                return metal::any(found.radiance != 0.0F) ? reaching() : Seen_light{};
            };
            return light.density > 0.0F && at.agrees(light.direction) && !at.is_straight_transmission(light.direction) ? seen() : Seen_light{};
        };
        return (... + shone(sources));
    }

    template <typename Carried>
    auto arriving(const material_path& path, const float distance, const Carried carried) const -> Seen_light {
        const bool viewed = path.density == INFINITY;
        const float3 direction(path.direction);
        const float3 scattered_at = float3(path.origin) - path.crossed * direction;
        const float2 interval(path.crossed, path.crossed + distance);
        const float3 shone = lamps().balanced(scattered_at, direction, interval, path.density, path.strength, viewed, carried);
        const auto surrounded = [&] {
            const Light_sample found = Environment{viewed && !metal::is_null_texture(view->background.radiance) ? view->background : view->environment}.found(scattered_at, direction);
            const Light_sample sky = viewed ? found : open(scattered_at, found);
            const float weight = viewed || has_state(path, material_path_state_scattered) ? 1.0F : safe_div(path.density, path.density + sky.density);
            const float3 reflected = viewed || metal::is_null_texture(view->reflection.radiance) ? sky.radiance : Environment{view->reflection}.radiance(direction);
            const float3 mirrored = float3(path.mirrored) * reflected;
            return Seen_light{metal::mix(sky.radiance, reflected, float3(path.mirrored)), mirrored} * (weight * sky.passed * carried(distance));
        };
        const Seen_light lamps_seen{shone, shone * float3(path.mirrored)};
        return distance < INFINITY ? lamps_seen : lamps_seen + surrounded();
    }

    // --- [BODIES]

    [[gnu::always_inline]] auto trace_segment(const material_path path, const uint key) const -> Path_segment {
        const float4 random = unit_draws(key);
        const auto flight = path_medium(path).free_path(float3(path.throughput), random.xy);
        const Hit hit = met(path.origin, path.direction, flight.distance, key, has_state(path, material_path_state_beneath));
        const bool scattered = hit.missed() && flight.distance < INFINITY;
        const float distance = hit.missed() ? flight.distance : hit.distance;
        const auto lighted = [&]() __attribute__((always_inline)) { return gained(path, arriving(path, distance, [&](const float reach) { return float3(path.throughput) * flight.passed(reach); })); };
        const material_path lit = has_state(path, material_path_state_buried) ? path : lighted();
        const material_path reached = with<&material_path::throughput>(lit, float3(path.throughput) * (scattered ? flight.scattered() : flight.passed(distance)));
        const auto turned = [&]() __attribute__((always_inline)) {
            const shading_medium_phase_lobe phase{path.asymmetry, 0.0F};
            const float cosine = phase.cosine(random.z);
            const float3 direction = cone_sample(basis(path.direction), cosine, random.w);
            const float3 carried(reached.throughput);
            const float chance = survival(carried, path.walked);
            const bool survives = unit_draws(key, 1U).x < chance;
            return with<&material_path::origin,
                &material_path::direction,
                &material_path::density,
                &material_path::strength,
                &material_path::crossed,
                &material_path::throughput,
                &material_path::walked,
                &material_path::state>(reached,
                float3(path.origin) + flight.distance * float3(path.direction),
                direction,
                phase(cosine),
                0.0F,
                0.0F,
                carried / metal::max(chance, FLT_MIN),
                path.walked + 1U,
                survives ? material_path_state(path.state | material_path_state_scattered) : material_path_state_ended);
        };
        const auto landed = [&]() __attribute__((always_inline)) { return hit.missed() ? with<&material_path::state>(reached, material_path_state_ended) : reached; };
        return {scattered ? turned() : landed(), hit};
    }

    [[gnu::always_inline]] auto diffuse_segment(const material_path path, const uint key) const -> Path_segment {
        const float3 entry(path.entry);
        const Medium medium = path_medium(path);
        const Hit near = met(path.origin, entry, INFINITY, key, true);
        const Hit far = met(path.origin, -entry, INFINITY, key, true);
        const auto depth = [&](const Hit hit) { return medium.extinction() * (hit.missed() ? FLT_MAX : hit.distance); };
        const auto slab = slab_of(diffusion_of(medium, path.asymmetry), {depth(near), depth(far), 1.0F, 1.0F});
        const float3 front = near.missed() ? float3(0.0F) : float3(path.throughput) * slab.above;
        const float3 back = far.missed() ? float3(0.0F) : float3(path.throughput) * slab.below;
        const float2 weight(luminance(metal::abs(front)), luminance(metal::abs(back)));
        const float portion = safe_div(weight.x, weight.x + weight.y, 1.0F);
        const bool returned = unit_draws(key).x < portion;
        const auto state = weight.x + weight.y > 0.0F ? material_path_state(path.state & ~material_path_state_scattered) : material_path_state_ended;
        return {
            with<&material_path::direction, &material_path::throughput, &material_path::state>(
                path, returned ? entry : -entry, returned ? front / metal::max(portion, FLT_MIN) : back / (1.0F - portion), state),
            returned ? near : far
        };
    }

    // --- [SURFACES]

    template <typename Response>
    [[gnu::always_inline]] auto left(
        const thread Scattering_response<Response>& lit, const material_path path, const thread Shading_point& at, const float distance, const metal::float3x4 random) const -> material_path {
        const Lamps<>::Choice lamp = lamps().sample(at.patch.point, float3(random[1].zw, random[2].w));
        const Light_sample sky = open(at.patch.point, Environment{view->environment}.sample(at.patch.point, random[1].xy));
        const Lit_sample above{sky, {sky.radiance, {}}, true};
        const Lit_sample shining{lamp.light, lamps().lamp_seen(lamp.lamp)};
        const Seen_light direct = illuminated(lit, at, path, above, shining);
        const float3 found = direct.radiance + float3(path.throughput) * safe_div(lit.response.lobes.outgoing.emitted, float3(view->white_luminance));
        const bool shown = path.density == INFINITY;
        const material_path lighted = gained(path, {found, shown ? direct.mirrored : float3(path.mirrored) * found});
        const Bsdf_sample next = lit.sample(random[2].xyz);
        const bool straight = at.is_straight_transmission(next.direction);
        const float risen = float(next.enters) * metal::max(metal::dot(next.direction, at.texel.outward), 0.0F);
        const float3 direction = metal::select(next.direction - 2.0F * risen * at.texel.outward, float3(path.direction), bool3(straight));
        const float3 kept = float3(path.throughput) * next.throughput * float(next.enters || at.agrees(next.direction));
        const float chance = survival(kept, path.bounce);
        const bool alive = random[0].y < chance;
        const material_path body = at.surrounded(path, next.direction, next.enters);
        return {
            .origin = at.lifted(direction),
            .density = straight ? path.density : next.density,
            .direction = direction,
            .crossed = float(straight) * (path.crossed + distance),
            .throughput = kept / metal::max(chance, FLT_MIN),
            .strength = straight ? path.strength : lamp.strength,
            .radiance = lighted.radiance,
            .asymmetry = body.asymmetry,
            .entry = at.texel.outward,
            .bounce = path.bounce + 1U,
            .absorption = body.absorption,
            .walked = path.walked,
            .scattering = body.scattering,
            .reflected = lighted.reflected,
            .mirrored = shown ? safe_div(next.mirrored, next.throughput) : float3(path.mirrored),
            .state = material_path_state(uint(alive)
                                         * (material_path_state_alive
                                             | uint(next.enters) * material_path_state_buried
                                             | uint(at.is_beneath(direction)) * material_path_state_beneath
                                             | (path.state & material_path_state_dispersed))),
        };
    }

    template <typename Draws>
    [[gnu::always_inline]] auto shaded(const uint2 pixel, const material_path path, const Hit hit, const Draws draws) const -> material_path {
        const bool emerging = has_state(path, material_path_state_buried);
        const device material_part& part = tables->parts[hit.part];
        const Shading_point met = surface(hit, float3(path.origin), float3(path.direction), float(!emerging) * -float3(path.direction));
        const auto continued = [&]() __attribute__((always_inline)) {
            return emerging ? with<&Shading_point::texel>(met,
                                  with<&Lit_surface::surface, &Lit_surface::base_slope_covariance, &Lit_surface::coat_slope_covariance>(met.texel, diffuse_exit_surface(), float3(0.0F), float3(0.0F)))
                            : met;
        };
        const Shading_point at = path.bounce == 0U && met.patch.sheet == support ? flashing(flakes_at(part, met.patch.place), view->view, sample_position(pixel), met) : continued();
        const uint first = 3U * path.bounce + 1U;
        const metal::float3x4 random(draws(first), draws(first + 1U), draws(first + 2U));
        const Shading_context context = at.texel.context(emerging ? at.texel.frame[2] : -float3(path.direction), view->exterior_ior);
        const auto strand = [&]() __attribute__((always_inline)) { return left(Scattering_response{bsdf(fiber_at(part.fiber, at), fiber_passage(at, context))}, path, at, hit.distance, random); };
        const auto layers = [&]() __attribute__((always_inline)) {
            const auto& material = at.texel.surface;
            const bool splits = material.dispersion * material.transmission.a * (1.0F - at.texel.walled()) > 0.0F;
            const bool dispersed = has_state(path, material_path_state_dispersed);
            const bool spectral = splits || (dispersed && material.film_weight * material.film_thickness > 0.0F);
            const float2 sample = spectral ? draws(0U).zw : random[0].xz;
            const auto spectrum = wavelength_bundle(sample.x, 0.0F);
            const uint lane = uint(sample.y * float(wavelength_lanes));
            const auto entered = [&]() __attribute__((always_inline)) {
                const float3 color = float(wavelength_lanes) * seen_bundle(spectrum(0U)).colors[int(lane)];
                return with<&material_path::throughput, &material_path::state>(path, float3(path.throughput) * color, material_path_state(path.state | material_path_state_dispersed));
            };
            const auto glass = [&]() __attribute__((always_inline)) {
                const float index = refractive_index(material.ior, material.dispersion)(spectrum(0U).at)[lane];
                return with<&Lit_surface::surface>(at.texel, with<&shading_surface_properties::ior, &shading_surface_properties::dispersion>(material, index, 0.0F));
            };
            const Lit_surface seen = splits ? glass() : at.texel;
            const Scattering_response lit{seen.viewed_along(with<&Shading_context::spectrum, &Shading_context::lane>(context, spectrum, spectral ? lane : wavelength_lanes))};
            return left(lit, splits && !dispersed ? entered() : path, at, hit.distance, random);
        };
        return Traces && at.is_strand() ? strand() : layers();
    }

    // --- [TRACING]

    [[gnu::always_inline]] auto opened(const uint2 pixel) const -> material_path {
        const Ray ray = camera_ray(*view, pixel);
        return {
            .origin = ray.origin,
            .density = INFINITY,
            .direction = ray.direction,
            .throughput = float3(1.0F),
            .state = material_path_state_alive,
        };
    }

    [[gnu::always_inline]] auto traced(const uint2 pixel, const material_path start) const -> material_path {
        const uint key = pixel_key(*view, pixel);
        const auto step = [&](const uint, const material_path path) __attribute__((always_inline)) {
            const uint drawn = pcg(uint4(key, path.bounce, path.walked, 1U)).x;
            const bool spent = path.walked >= view->scatterings && has_state(path, material_path_state_scattered);
            const Path_segment flight = spent ? diffuse_segment(path, drawn) : trace_segment(path, drawn);
            const bool lands = has_state(flight.path, material_path_state_alive) && !flight.hit.missed();
            const bool strays = has_state(flight.path, material_path_state_scattered) && flight.hit.missed();
            const auto stopped = [&]() __attribute__((always_inline)) { return strays ? flight.path : with<&material_path::state>(flight.path, material_path_state_ended); };
            return lands && path.bounce <= view->bounces ? shaded(pixel, flight.path, flight.hit, draws(*view, pixel)) : stopped();
        };
        return fold(Steps<material_path_steps>(), start, step, [](const material_path& path) { return has_state(path, material_path_state_alive); });
    }

    // --- [GUIDES]

    auto guide(const metal::array<metal::texture2d<float, metal::access::write>, guide_planes> planes,
        const metal::texture2d<uint, metal::access::write> identities,
        const uint2 target,
        const Ray ray,
        const Hit& touched,
        const thread Shading_point& front,
        const thread Shown_surface& shown,
        const uint key) const -> void {
        const thread Shading_point& at = shown.at;
        const device material_shape_instance& shape = tables->instances[shown.hit.instance];
        const shading_camera_view camera = view->view;
        const bool found = !shown.hit.missed();
        const bool changed = found && shape.changed > view->seen;
        const auto put = [&](const auto picture, const auto value) { metal::is_null_texture(picture) ? void() : picture.write(value(), target); };
        const auto projected = [&](const auto& from, const float3 point) { return camera_pixel(from, found ? float4(point, 1.0F) : float4(ray.direction, 0.0F)); };
        const Projected now = projected(camera.camera, at.patch.point);
        const auto moved = [&] {
            const float3 offset = at.patch.point - shape.frame.placed(at.patch.local);
            const Projected before = projected(view->previous, shape.moved > view->seen ? shape.previous.placed(at.patch.local) + offset : at.patch.point);
            const float4 motion(before.point - now.point, float(!changed), before.depth - now.depth);
            return metal::select(float4(0.0F, 0.0F, float(!changed), 0.0F), motion, metal::isfinite(motion));
        };
        const auto reflection = [&] { return touched.distance + mirrored(front, ray.direction, key) - shown.hit.distance; };
        const auto identity = [&] {
            const device material_shape_instance& named = tables->instances[touched.instance];
            const device material_part& part = tables->parts[touched.part];
            const uint piece = part.objects != nullptr ? part.objects[touched.primitive] : 0U;
            return touched.missed() ? uint4(0U) : uint4(viewport_identity_packed({named.object + piece, part.material, named.cut}), 0U, 0U);
        };
        put(planes[guide_normals], [&] { return float4(at.texel.frame[2], 0.0F); });
        put(planes[guide_diffuse], [&] { return float4(shown.reflectance(0), 1.0F); });
        put(planes[guide_specular], [&] { return float4(shown.reflectance(1), 1.0F); });
        put(planes[guide_depths], [&] { return float4(found ? camera.depth.stored(now.depth) : camera.depth.empty); });
        put(planes[guide_motions], moved);
        put(planes[guide_roughness], [&] { return float4(metal::sqrt(metal::sqrt(at.texel.variance()))); });
        put(planes[guide_reflections], [&] { return float4(found ? metal::min(reflection(), float(HALF_MAX)) : 0.0F); });
        put(planes[guide_changes], [&] { return float4(float(changed)); });
        put(identities, identity);
    }
};

// --- [PICTURES]

struct Gathered_light {
    metal::texture2d<float, metal::access::read_write> picture;
    metal::texture2d<float, metal::access::read_write> reflected;

    auto gather(const uint frame, const bool opens, const uint2 target, const Seen_light light, const float covered) const -> void {
        const float share = 1.0F / (float(frame) + 1.0F);
        const bool holds = present(light.radiance) && present(light.mirrored);
        const auto joined = [&](const metal::texture2d<float, metal::access::read_write> plane, const float3 color) {
            const float4 before = opens && frame == 0U ? float4(0.0F) : plane.read(target);
            plane.write((opens ? 1.0F - share : 1.0F) * before + share * (holds ? float4(color, covered) : float4(0.0F)), target);
        };
        joined(picture, light.radiance);
        metal::is_null_texture(reflected) ? void() : joined(reflected, light.mirrored);
    }
};

// --- [CHARTS]

struct Chart {
    float3 position;
    float3 across;
    float3 down;
    float2 place;
    float rise;

    static auto mapped(const float2 place, const float rise, const Dual<2>& x, const Dual<2> y, const Dual<2> z) -> Chart {
        return {float3(x.value, y.value, z.value), float3(x.slope.x, y.slope.x, z.slope.x), float3(x.slope.y, y.slope.y, z.slope.y), place, rise};
    }
};

auto sphere(const material_grid grid, const float2 place, const Dual<2>& x, const Dual<2> y) -> Chart {
    const float radius = metal::min(grid.size.x, grid.size.y) / math_tau;
    const Dual<2> squared = min((x * x + y * y) * (1.0F / (radius * radius)), M_PI_F * M_PI_F);
    const float angle = metal::sqrt(squared.value);
    const float ratio = safe_div(metal::sin(angle), angle, 1.0F);
    const float cosine = metal::cos(angle);
    const Dual<2> narrowing = squared.mapped(ratio, safe_div(cosine - ratio, 2.0F * squared.value, -1.0F / 6.0F));
    return Chart::mapped(place, float(angle < M_PI_F), x * narrowing, y * narrowing, squared.mapped(radius * cosine, -0.5F * radius * ratio));
}

auto cube(const material_grid grid, const uint2 face, const float2 local, const float width) -> Chart {
    const uint side = face.y * 3U + face.x;
    const float half_width = 0.5F * width;
    const float radius = grid.rounding * half_width;
    const auto bent = [&](const Dual<2> flat) { return flat - min(max(flat, radius - half_width), half_width - radius); };
    const Dual<2> x = Dual<2>::variable(local.x - half_width, 0);
    const Dual<2> y = -Dual<2>::variable(local.y - half_width, 1);
    const Dual<2> z = radius;
    const Dual<2> scale = Dual<2>(radius) / sqrt(bent(x) * bent(x) + bent(y) * bent(y) + z * z);
    const auto rounded = [&](const Dual<2> flat) { return flat - bent(flat) + bent(flat) * scale; };
    const Dual<2> outer = z * scale + (half_width - radius);
    const float sense = 1.0F - 2.0F * float(side & 1U);
    const float edge = half_width - metal::max(metal::abs(x.value), metal::abs(y.value));
    const float2 place = float2(face) * width + local;
    const float share = metal::smoothstep(0.0F, radius, edge);
    const auto turned = [&](const Dual<2>& east, const Dual<2> north, const Dual<2> up) { return Chart::mapped(place, share, east, north, up); };
    return side < 2U   ? turned(rounded(x) * sense, rounded(y), outer * sense)
           : side < 4U ? turned(outer * sense, rounded(x) * sense, rounded(y))
                       : turned(rounded(x) * -sense, outer * sense, rounded(y));
}

auto position_chart(const material_grid grid, const metal::texture2d<float, metal::access::read> positions, const float2 place) -> Chart {
    const float2 texel = float2(grid.size) / float2(texture_extent(positions));
    const uint2 at = metal::min(uint2(place / texel), texture_extent(positions) - 1U);
    const float4 point = positions.read(at);
    return {
        present(point.xyz, point.w > 0.0F),
        surface_delta(positions, at, point.xyz, int2(1, 0)) / texel.x,
        surface_delta(positions, at, point.xyz, int2(0, 1)) / texel.y,
        place,
        1.0F,
    };
}

auto sample_chart(const material_grid grid, const metal::texture2d<float, metal::access::read> positions, const uint2 node, const uint2 nodes, const uint2 face, const uint2 cells) -> Chart {
    const float width = metal::min(grid.size.x / 3.0F, 0.5F * grid.size.y);
    const float2 place = float2(node) / float2(nodes - 1U) * float2(grid.size);
    const float2 centered = place - 0.5F * float2(grid.size);
    switch (grid.form) {
    case material_form_sphere:
        return sphere(grid, place, Dual<2>::variable(centered.x, 0), -Dual<2>::variable(centered.y, 1));
    case material_form_cube:
        return cube(grid, face, float2(metal::min(node - face * cells, cells - 1U)) / float2(cells - 1U) * width, width);
    case material_form_plane:
    case material_form_positions:
    case material_form_mesh:
    case material_form_strands:
        return position_chart(grid, positions, place);
    }
}

// --- [ENVIRONMENT]

auto panorama_direction(const float2 at) -> float3 {
    const float height = (0.5F - at.y) * M_PI_F;
    return float3(metal::cos(height) * bearing((0.5F - at.x) * math_tau), metal::sin(height));
}

auto panorama_radiance(const metal::texture2d<float, metal::access::sample> panorama, const float3 direction, const float breadth) -> float3 {
    constexpr metal::sampler around(metal::filter::linear, metal::mip_filter::linear, metal::s_address::repeat, metal::t_address::clamp_to_edge);
    const float2 at(0.5F - metal::precise::atan2(direction.y, direction.x) / math_tau, 0.5F - metal::asin(metal::clamp(direction.z, -1.0F, 1.0F)) * M_1_PI_F);
    return panorama.sample(around, at, metal::level(metal::max(metal::log2(breadth * float(panorama.get_height()) * M_1_PI_F), 0.0F))).rgb;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [FORMS]

[[kernel]] void material_grid_mesh(const metal::texture2d<float, metal::access::read> positions [[texture(0)]],
    device material_vertex* vertices [[buffer(0)]],
    device uint* indices [[buffer(1)]],
    constant material_grid& grid [[buffer(2)]]) {
    constexpr uint2 faces(3U, 2U);
    const uint2 node = grid_position();
    const uint2 nodes(grid.columns, grid.rows);
    const bool cubic = grid.form == material_form_cube;
    const uint2 cells = cubic ? nodes / faces : nodes;
    const auto face_of = [&](const uint2 at) { return metal::min(at / cells, faces - 1U); };
    const Chart chart = sample_chart(grid, positions, node, nodes, face_of(node), cells);
    const float3 facing = safe_normalize(metal::cross(chart.down, chart.across));
    const float3 outward = metal::any(facing != 0.0F) ? facing : safe_normalize(chart.position);
    const uint at = node.y * nodes.x + node.x;
    vertices[at] = {chart.position + grid.height * chart.rise * outward, outward, float2(grid.origin) + chart.place, chart.rise};

    const bool torn = cubic && metal::any(face_of(node) != face_of(node + 1U));
    const metal::array<uint, 6> quad{{at, at + nodes.x, at + 1U, at + 1U, at + nodes.x, at + nodes.x + 1U}};
    const uint first = 6U * (node.y * (nodes.x - 1U) + node.x);
    each(Steps<6U>(metal::all(node + 1U < nodes) ? 6U : 0U), [&](const uint corner) { indices[first + corner] = torn ? at : quad[corner]; });
}

[[kernel]] void material_body_mesh(device material_vertex* vertices [[buffer(0)]], constant material_triangles& body [[buffer(1)]]) {
    const uint at = grid_position().x;
    const uint first = 3U * (body.order != nullptr ? body.order[at] : at);
    const auto cornered = [&](const auto of) { return metal::float3x3(of(first), of(first + 1U), of(first + 2U)); };
    const metal::float3x3 points = cornered([&](const uint corner) { return float3(body.positions[body.corners[corner]]); });
    const float3 across = points[1] - points[0];
    const float3 along = points[2] - points[0];
    const float3 facing = safe_normalize(metal::cross(across, along));
    const float3 scale(body.scale);
    const float3 size = metal::abs(metal::cross(across * scale, along * scale));
    const uint axis = size.z >= metal::max(size.x, size.y) ? 2U : uint(size.y > size.x);
    const float sense = metal::copysign(1.0F, facing[axis]);
    const auto laid = [&](const float3 point) { return axis == 2U ? float2(point.x, -sense * point.y) : float2(axis == 0U ? sense * point.y : -sense * point.x, -point.z); };
    const auto place = [&](const uint corner) {
        const auto stated = [&] {
            const float2 coordinate(body.coordinates[first + corner]);
            return float2(coordinate.x, 1.0F - coordinate.y) * float2(body.extent);
        };
        return body.coordinates != nullptr ? stated() : laid(points[int(corner)] * scale);
    };
    each(Steps<3U>(), [&](const uint corner) {
        const float3 normal = body.normals != nullptr ? float3(body.normals[first + corner]) : facing;
        const float3 outward = safe_normalize(normal / scale) / scale;
        vertices[3U * at + corner] = {points[int(corner)], outward, place(corner), body.rise};
    });
}

[[kernel]] void material_relief_ranges(const metal::texture2d_array<float, metal::access::sample> rows [[texture(0)]],
    const metal::texture2d<float, metal::access::read> finer [[texture(1)]],
    metal::texture2d<float, metal::access::write> ranges [[texture(2)]],
    constant uint2& slices [[buffer(0)]],
    device packed_float2& whole [[buffer(1)]]) {
    const bool opens = metal::is_null_texture(finer);
    const uint2 at = grid_position();
    const uint2 extent = texture_extent(ranges);
    const uint2 size = opens ? texture_extent(rows) : texture_extent(finer);
    const uint2 first = metal::min(2U * at, size - 1U);
    const uint2 count = metal::select(metal::min(2U * at + 2U, size), size, at + 1U == extent) - first + uint(opens);
    const float4 found = fold(Steps<16U>(count.x * count.y), float4(INFINITY, -INFINITY, INFINITY, -INFINITY), [&](const uint index, const float4 held) {
        const uint2 texel = first + uint2(index % count.x, index / count.x);
        const auto span = [&] {
            const float ground = rows.read(texel % size, slices.x).x;
            const float3 layer = slices.x != slices.y ? rows.read(texel % size, slices.y).xyz : float3(0.0F);
            const float2 range = layer.z > 0.0F ? float2(metal::min(ground, layer.y), metal::max(ground, layer.x)) : float2(ground);
            return float4(range, layer.zz);
        };
        const float4 read = opens ? span() : finer.read(texel);
        return float4(metal::fmin(held.xz, read.xz), metal::fmax(held.yw, read.yw)).xzyw;
    });
    ranges.write(found, at);
    metal::all(extent == 1U) ? void(whole = found.xy) : void();
}

[[kernel]] void material_relief_boxes(device packed_float3* boxes [[buffer(0)]], const device material_part& part [[buffer(1)]]) {
    const uint primitive = grid_position().x;
    const Shell shell = Shell::of(part, primitive);
    const metal::float2x3 bounds = shell.bounds(shell.heights(part));
    const float3 spare = 0x1p-20F * metal::max(metal::abs(bounds[0]), metal::abs(bounds[1]));
    const bool stands = present(shell.points[0] + shell.points[1] + shell.points[2]) && present(bounds[0]) && present(bounds[1]);
    boxes[2U * primitive] = stands ? bounds[0] - spare : float3(0.0F);
    boxes[2U * primitive + 1U] = stands ? bounds[1] + spare : float3(0.0F);
}

// --- [MAPS]

[[kernel]] void material_sky_search(const metal::texture2d<float, metal::access::sample> panorama [[texture(0)]], device material_sky_cell* cells [[buffer(0)]], constant uint& level [[buffer(1)]]) {
    struct Reading {
        float brightest;
        uint column;
        float sum;
    };

    constexpr uint widest = 16384U;
    const uint2 cell = grid_position();
    const uint2 size(panorama.get_width(level), panorama.get_height(level));
    const uint first = cell.x * size.x / material_sky_sectors;
    const uint count = (cell.x + 1U) * size.x / material_sky_sectors - first;
    const auto toward = [&](const uint column) { return panorama_direction((float2(column, cell.y) + 0.5F) / float2(size)); };
    const Reading read = fold(Steps<widest>(count), Reading{0.0F, first, 0.0F}, [&](const uint step, const Reading held) {
        const float light = luminance(panorama.read(uint2(first + step, cell.y), level).rgb);
        return Reading{metal::max(light, held.brightest), light > held.brightest ? first + step : held.column, held.sum + light};
    });
    const float3 brightest = toward(read.column);
    const float share = metal::max(brightest.z, 0.0F) * metal::length(brightest.xy) * 2.0F * M_PI_F / float(size.x * size.y);
    cells[cell.y * material_sky_sectors + cell.x] = {brightest, read.brightest, M_PI_F * share * read.sum, share * float(count)};
}

[[kernel]] void material_sun_measure(const metal::texture2d<float, metal::access::sample> panorama [[texture(0)]],
    const device material_sky_cell* cells [[buffer(0)]],
    constant uint& count [[buffer(1)]],
    constant float& breadth [[buffer(2)]],
    device material_sun_ring* rings [[buffer(3)]]) {
    struct Ring {
        float3 radiance;
        float3 lean;
    };

    constexpr uint spokes = 64U;
    constexpr uint most_cells = 1U << 16U;
    const uint ring = grid_position().x;
    const uint brightest = fold(Steps<most_cells>(count), 0U, [&](const uint at, const uint held) { return cells[at].toward.z > 0.0F && cells[at].brightest > cells[held].brightest ? at : held; });
    const float3 toward(cells[brightest].toward);
    const metal::float3x3 frame = basis(toward);
    const float angle = (float(ring) + 0.5F) * breadth;
    const Ring sum = fold(Steps<spokes>(), Ring{float3(0.0F), float3(0.0F)}, [&](const uint spoke, const Ring held) {
        const float3 aside = frame * float3(bearing(math_tau * (float(spoke) + 0.5F * float(ring % 2U)) / float(spokes)), 0.0F);
        const float3 light = panorama_radiance(panorama, metal::sin(angle) * aside + metal::cos(angle) * toward, breadth);
        return Ring{held.radiance + light, held.lean + luminance(light) * aside};
    });
    const float3 mean = sum.radiance / float(spokes);
    rings[ring] = {packed_float3(mean), luminance(mean), packed_float3(sum.lean / float(spokes)), packed_float3(toward)};
}

[[kernel]] void material_environment_map(metal::texture2d<float, metal::access::write> map [[texture(0)]],
    const metal::texture2d<float, metal::access::sample> panorama [[texture(1)]],
    constant shading_light_studio& studio [[buffer(0)]],
    constant material_sky_patch& patch [[buffer(1)]]) {
    const float tap = metal::sqrt(4.0F * M_PI_F) * graphics::shading::map_reach / float(graphics::shading::map_taps * map.get_width());
    const float rim = metal::cos(metal::min(patch.radius + 2.0F * tap, M_PI_F));
    const auto seen = [&, studio = studio, patch = patch](const float2 position) {
        const float3 direction = octahedral_direction(position);
        const bool patched = patch.radius > 0.0F && metal::dot(direction, float3(patch.toward)) > rim;
        return metal::is_null_texture(panorama) ? Studio{studio}.radiance(direction) : patched ? float3(patch.radiance) : panorama_radiance(panorama, direction, tap);
    };
    const uint2 texel = grid_position();
    map.write(graphics::shading::integrate_environment_texel(texel, float2(texture_extent(map)), seen), texel);
}

[[kernel]] void material_environment_filter(
    metal::texture2d<float, metal::access::write> filtered [[texture(0)]], constant shading_light_environment& source [[buffer(0)]], constant uint2& level [[buffer(1)]]) {
    constexpr uint taps = 256U;
    constexpr float3 view(0.0F, 0.0F, 1.0F);
    const Environment environment{source};
    const metal::float3x3 frame = basis(octahedral_direction(float2(grid_position()) / float2(texture_extent(filtered) - 1U)));
    const bool diffuse = level.x + 1U == level.y;
    const Microfacets facets = Microfacets::rough(float(level.x) / float(level.y - 2U));
    const float4 sum = fold(Steps<taps>(), float4(0.0F), [&](const uint tap, const float4 held) {
        const float2 random((float(tap) + 0.5F) / float(taps), float(metal::reverse_bits(tap)) * 0x1p-32F);
        const auto gathered = [&](const float3 local, const float weight, const float density) {
            return weight > 0.0F ? held + weight * float4(environment.radiance(environment.outward(frame * local), 1.0F / (float(taps) * density)), 1.0F) : held;
        };
        const auto spread = [&] {
            const float3 local = cap_direction(bearing(math_tau * random.y), 1.0F - metal::sqrt(1.0F - random.x));
            return gathered(local, 1.0F, local.z * M_1_PI_F);
        };
        const auto mirrored = [&] {
            const float3 half_vector = facets.visible_normal(view, random.yx);
            const float3 local = metal::reflect(-view, half_vector);
            return gathered(local, local.z, 0.25F * facets.distribution(half_vector) * facets.masking(view));
        };
        return diffuse ? spread() : mirrored();
    });
    filtered.write(float4(sum.rgb / sum.w, 1.0F), grid_position());
}

// --- [INTERSECTIONS]

[[intersection(
    triangle, metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data, metal::raytracing::instancing)]] auto
material_opening(const uint instance [[instance_id]],
    const uint geometry [[geometry_id]],
    const uint primitive [[primitive_id]],
    const float2 share [[barycentric_coord]],
    const float3 direction [[direction]],
    const device material_tables* tables [[user_data_buffer]],
    ray_data Ray_payload& ray [[payload]]) -> bool {
    const Hit hit{.instance = instance, .part = tables->instances[instance].first + geometry, .primitive = primitive, .at = float3(share, 0.0F)};
    const Opening met = opening_at(*tables, hit, direction, ray.passed, ray.exterior_ior, ray.draw, ray.shadows);
    ray.passed = met.passed;
    return met.stops;
}

[[intersection(
    bounding_box, metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data, metal::raytracing::instancing)]] auto
material_relief_opening(const uint instance [[instance_id]],
    const uint geometry [[geometry_id]],
    const uint primitive [[primitive_id]],
    const float3 origin [[origin]],
    const float3 direction [[direction]],
    const float nearest [[min_distance]],
    const float farthest [[max_distance]],
    const bool closed [[opaque]],
    const device material_tables* tables [[user_data_buffer]],
    ray_data Ray_payload& ray [[payload]]) -> Relief_intersection {
    const uint index = tables->instances[instance].first + geometry;
    const auto passes = [&](const thread Hit& found) {
        const Opening met = opening_at(*tables, with<&Hit::instance, &Hit::part>(found, instance, index), direction, ray.passed, ray.exterior_ior, ray.draw, ray.shadows);
        ray.passed = met.passed;
        return met.stops;
    };
    const Hit hit =
        relief_met(tables->parts[index], primitive, origin, direction, {nearest, farthest}, ray.beneath, closed && ray.shadows, [&](const thread Hit& found) { return closed || passes(found); });
    hit.missed() ? void() : void(ray.met = float4(hit.at, float(hit.side)));
    return {!hit.missed(), hit.distance};
}

// --- [PICTURES]

MEANING("Full groups start at mid-height and visit each band in turn so the queue learns the cost of the picture even where it starts with sky. The short tail keeps its rows") static inline auto
traced_row(const uint row, const uint height) -> uint {
    constexpr uint side = material_path_side;
    const uint groups = height / side;
    const uint group = row / side;
    const uint band = group % side;
    const uint across = band * (groups / side) + metal::min(band, groups % side) + group / side;
    const uint placed = (groups / 2U + across) % metal::max(groups, 1U);
    return group < groups ? placed * side + row % side : row;
}

template <bool Traces>
[[kernel]] void traced(metal::texture2d<float, metal::access::read_write> picture [[texture(0)]],
    metal::texture2d<float, metal::access::read_write> reflected [[texture(1)]],
    const metal::raytracing::instance_acceleration_structure shapes [[buffer(0)]],
    const device material_tables& tables [[buffer(1)]],
    constant material_path_view& view [[buffer(2)]],
    constant shading_light* lights [[buffer(3)]],
    constant metal::raytracing::intersection_function_buffer_arguments& openings [[buffer(4)]],
    device material_path* paths [[buffer(5)]],
    constant uint& faces [[buffer(6)]]) {
    const uint2 index = grid_position();
    const uint2 pixel(index.x, traced_row(index.y, view.view.camera.lens.height));
    const uint2 target = pixel + uint2(view.corner.x, view.corner.y);
    const uint slot = view.rounds > 1U ? (index.y - view.row) * view.view.camera.lens.width + index.x : 0U;
    const bool lasts = view.round + 1U < view.rounds;
    const Scene<Traces> scene{&view, &tables, lights, shapes, &openings, &faces};
    const auto advanced = [&](const material_path& start) {
        const material_path path = scene.traced(pixel, start);
        const bool ended = !lasts || !has_state(path, material_path_state_alive);
        lasts ? void(paths[slot] = ended ? material_path{} : path) : void();
        ended ? Gathered_light{picture, reflected}.gather(view.frame, true, target, {float3(path.radiance), float3(path.reflected)}, float(path.bounce > 0U)) : void();
    };
    const material_path held = view.round == 0U ? scene.opened(pixel) : paths[slot];
    has_state(held, material_path_state_alive) ? advanced(held) : void();
}

template <bool Traces>
[[kernel]] void shaded(metal::texture2d<float, metal::access::read_write> picture [[texture(0)]],
    metal::texture2d<float, metal::access::read_write> reflected [[texture(1)]],
    const metal::array<metal::texture2d<float, metal::access::write>, guide_planes> guides [[texture(2)]],
    metal::texture2d<uint, metal::access::write> identities [[texture(10)]],
    metal::texture2d<float, metal::access::write> places [[texture(11)]],
    metal::texture2d<float, metal::access::write> steps [[texture(12)]],
    metal::texture2d<uint, metal::access::write> parts [[texture(13)]],
    metal::texture2d<float, metal::access::write> depths [[texture(14)]],
    metal::texture2d_array<float, metal::access::read> formed_rows [[texture(15)]],
    metal::texture2d<uint, metal::access::read> formed_parts [[texture(16)]],
    const metal::raytracing::instance_acceleration_structure shapes [[buffer(0)]],
    const device material_tables& tables [[buffer(1)]],
    constant material_path_view& view [[buffer(2)]],
    constant shading_light* lights [[buffer(3)]],
    constant metal::raytracing::intersection_function_buffer_arguments& openings [[buffer(4)]],
    const device packed_float3* corners [[buffer(5)]],
    constant uint& faces [[buffer(6)]]) {
    const uint2 pixel = grid_position();
    const uint2 target = pixel + uint2(view.corner.x, view.corner.y);
    const Ray ray = metal::is_null_texture(picture) ? world_ray(view.view, sample_position(pixel)) : camera_ray(view, pixel);
    const uint key = pixel_key(view, pixel);
    const Formed_rows formed{formed_rows, formed_parts, view.formed};
    const Scene<Traces> scene{&view, &tables, lights, shapes, &openings, &faces};
    const Hit hit = scene.met(ray.origin, ray.direction, INFINITY, key);
    const Patch patch = hit.missed() ? Patch{} : scene.patch(hit, ray.origin, ray.direction);
    const auto shown = [&]() __attribute__((always_inline)) {
        const float2 apart = metal::abs(camera_pixel(view.view, float4(patch.point, 1.0F)).point - sample_position(pixel));
        const Formed_rows seen = with<&Formed_rows::held>(formed, metal::all(apart <= 1.0F) ? formed.held : 0UL);
        return hit.missed() ? Shading_point{} : shown_point(seen, tables, hit.part, view.view, pixel, patch, -ray.direction);
    };
    const auto pointed = [&] {
        const float3 corner = hit.missed() ? float3(0.0F) : float3(corners[hit.part]);
        const metal::float2x2 footprint = pixel_footprint(view.view, sample_position(pixel), patch);
        const float4 step(footprint[0], footprint[1]);
        const bool seen = corner.z != 0.0F && !hit.strand && present(step) && metal::determinant(footprint) != 0.0F;
        const auto body = [&] {
            const metal::float3x3 frame = transform(tables.instances[hit.instance].frame.axes);
            const float3 scale(metal::length(frame[0]), metal::length(frame[1]), metal::length(frame[2]));
            const auto local = [&](const float3 way) { return safe_div(way * frame, scale); };
            const metal::float2x3 tangent(patch.plane.across, patch.plane.down);
            const float3 dx = local(tangent * footprint[0]);
            const float3 dy = local(tangent * footprint[1]);
            const float outward = metal::copysign(1.0F, metal::dot(metal::cross(dx, dy), local(patch.plane.outward)));
            places.write(float4(float3(corner.xy, 0.0F) + scale * patch.local, 1.0F), pixel);
            steps.write(float4(dx.xy, dy.xy), pixel);
            depths.write(float4(dx.z, dy.z, outward, 0.0F), pixel);
        };
        const auto plane = [&] {
            places.write(float4(corner.xy + patch.place, 0.0F, float(seen)), pixel);
            steps.write(step, pixel);
        };
        (seen && corner.z < 0.0F) ? body() : plane();
        parts.write(seen ? hit.part : ~0U, pixel);
    };
    const auto surfaced = [&] {
        const Shown_surface seen = scene.shown(ray, hit, scene.seen(hit, ray.origin, ray.direction), key);
        const float3 color = metal::min(seen.reflectance(0) + seen.reflectance(1), 1.0F);
        Gathered_light{picture, reflected}.gather(view.frame, true, target, {color, seen.hit.missed() ? float3(0.0F) : seen.at.texel.frame[2]}, float(!seen.hit.missed()));
    };
    const auto guided = [&] {
        const Shading_point front = scene.seen(hit, ray.origin, ray.direction);
        const Shown_surface mapped = scene.shown(ray, hit, front, key);
        const bool direct = mapped.hit.distance == hit.distance && formed.shows(pixel, hit.part);
        scene.guide(guides, identities, target, ray, hit, front, direct ? with<&Shown_surface::at>(mapped, shown()) : mapped, key);
    };
    const auto lit = [&] {
        const Shading_point at = shown();
        const float covered = hit.missed() ? 0.0F : Traces ? 1.0F : at.texel.surface.opacity;
        const bool opens = view.round == 0U;
        Gathered_light{picture, reflected}.gather(view.frame, opens, target, scene.lit(ray, at, hit, covered), covered * float(opens));
    };
    !metal::is_null_texture(places) ? pointed() : metal::is_null_texture(picture) ? guided() : view.surfaces != 0U ? surfaced() : lit();
}

INSTANTIATE("material_traced", kernel, traced, true);
INSTANTIATE("material_traced_plane", kernel, traced, false);
INSTANTIATE("material_shaded", kernel, shaded, true);
INSTANTIATE("material_shaded_plane", kernel, shaded, false);
