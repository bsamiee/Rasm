#include <metal_stdlib>

#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/geometry.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"
#include "paths.h"

namespace {

using shading::surface_delta;

// --- [TYPES] ---------------------------------------------------------------------------

struct Chart {
    float3 position;
    float3 across;
    float3 down;
    float2 place;
    float relief;
    bool full;

    static auto mapped(const material_relief relief, const float2 place, const float share, const bool full, const Dual<2> x, const Dual<2> y, const Dual<2> z) -> Chart {
        return {float3(x.value, y.value, z.value), float3(x.slope.x, y.slope.x, z.slope.x), float3(x.slope.y, y.slope.y, z.slope.y), float2(relief.origin) + place, share, full};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto plane(const material_relief relief, const float2 place, const Dual<2> x, const Dual<2> y) -> Chart { return Chart::mapped(relief, place, 1.0F, false, x, y, 0.0F); }

auto sphere(const material_relief relief, const float2 place, const Dual<2> x, const Dual<2> y) -> Chart {
    const float radius = metal::min(relief.size.x, relief.size.y) / math_tau;
    const Dual<2> squared = min((x * x + y * y) * (1.0F / (radius * radius)), M_PI_F * M_PI_F);
    const float angle = metal::sqrt(squared.value);
    const float ratio = safe_div(metal::sin(angle), angle, 1.0F);
    const float cosine = metal::cos(angle);
    const Dual<2> narrowing = squared.mapped(ratio, safe_div(cosine - ratio, 2.0F * squared.value, -1.0F / 6.0F));
    return Chart::mapped(relief, place, float(angle < M_PI_F), true, x * narrowing, y * narrowing, squared.mapped(radius * cosine, -0.5F * radius * ratio));
}

auto cube(const material_relief relief, const uint2 face, const float2 local, const float width) -> Chart {
    const uint side = face.y * 3U + face.x;
    const float half_width = 0.5F * width;
    const float radius = relief.rounding * half_width;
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
    const auto turned = [&](const Dual<2> east, const Dual<2> north, const Dual<2> up) { return Chart::mapped(relief, place, share, true, east, north, up); };
    return side < 2U   ? turned(rounded(x) * sense, rounded(y), outer * sense)
           : side < 4U ? turned(outer * sense, rounded(x) * sense, rounded(y))
                       : turned(rounded(x) * -sense, outer * sense, rounded(y));
}

auto position_chart(const material_relief relief, const metal::texture2d<float, metal::access::read> positions, const float2 place) -> Chart {
    const float2 texel = float2(relief.size) / float2(texture_extent(positions));
    const uint2 at = metal::min(uint2(place / texel), texture_extent(positions) - 1U);
    const float4 point = positions.read(at);
    return {
        present(point.xyz, point.w > 0.0F),
        surface_delta(positions, at, point.xyz, int2(1, 0)) / texel.x,
        surface_delta(positions, at, point.xyz, int2(0, 1)) / texel.y,
        float2(relief.origin) + place,
        1.0F,
        true
    };
}

auto sample_chart(const material_relief relief, const metal::texture2d<float, metal::access::read> positions, const uint2 node, const uint2 grid, const uint2 face, const uint2 cells) -> Chart {
    const float width = metal::min(relief.size.x / 3.0F, 0.5F * relief.size.y);
    const float2 place = float2(node) / float2(grid - 1U) * float2(relief.size);
    const float2 centered = place - 0.5F * float2(relief.size);
    const Dual<2> x = Dual<2>::variable(centered.x, 0);
    const Dual<2> y = -Dual<2>::variable(centered.y, 1);
    switch (relief.form) {
    case material_form_plane:
    case material_form_mesh:
    case material_form_strands:
        return plane(relief, place, x, y);
    case material_form_sphere:
        return sphere(relief, place, x, y);
    case material_form_cube:
        return cube(relief, face, float2(metal::min(node - face * cells, cells - 1U)) / float2(cells - 1U) * width, width);
    case material_form_positions:
        return position_chart(relief, positions, place);
    }
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void material_relief_mesh(const metal_layered_texture rows [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    device material_vertex* vertices [[buffer(0)]],
    device uint* indices [[buffer(1)]],
    constant material_relief& relief [[buffer(2)]]) {
    constexpr metal::sampler tiled(metal::filter::linear, metal::address::repeat);
    constexpr uint2 faces(3U, 2U);
    const uint2 node = grid_position();
    const uint2 whole(relief.columns, relief.rows);
    const uint2 grid = whole - 2U;
    const uint2 cells = relief.form == material_form_cube ? grid / faces : grid;
    const auto face_of = [&](const uint2 at) { return metal::min(at / cells, faces - 1U); };
    const uint2 inner = uint2(metal::clamp(int2(node) - 1, 0, int2(grid) - 1));
    const Chart chart = sample_chart(relief, positions, inner, grid, face_of(inner), cells);
    const bool wall = metal::any(inner + 1U != node);
    const bool has_height_map = !metal::is_null_texture(rows) && relief.height_slice < rows.get_array_size();
    const float height = has_height_map ? rows.sample(tiled, chart.place / float2(relief.extent), relief.height_slice, metal::level(0.0F)).x : relief.height;
    const float3 outward = safe_normalize(metal::cross(chart.down, chart.across));
    const float raised = wall && !chart.full ? -relief.thickness : height * chart.relief;
    const uint at = node.y * whole.x + node.x;
    const float open = float(!wall);
    vertices[at] = {chart.position + raised * outward, open * chart.across, open * chart.down, chart.place};

    const uint last = whole.x * whole.y - 1U;
    const bool cell = metal::all(node + 1U < whole);
    const bool torn = cell && relief.form == material_form_cube && metal::any(face_of(inner) != face_of(inner + 1U));
    const bool closing = !chart.full && relief.thickness > 0.0F;
    const bool absent = torn || ((wall || metal::any(node + 1U >= whole - 1U)) && !closing);
    const metal::array<uint, 6> quad{{at, at + whole.x, at + 1U, at + 1U, at + whole.x, at + whole.x + 1U}};
    const metal::array<uint, 6> back{{0U, whole.x - 1U, last + 1U - whole.x, last + 1U - whole.x, whole.x - 1U, last}};
    const uint first = 6U * (cell ? node.y * (whole.x - 1U) + node.x : (whole.x - 1U) * (whole.y - 1U));
    each(Steps<6U>(cell || at == last ? 6U : 0U), [&](const uint corner) { indices[first + corner] = absent ? at : cell ? quad[corner] : back[corner]; });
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
        return body.coordinates != nullptr ? stated() : laid(points[corner] * scale);
    };
    const metal::float3x2 places(place(0U), place(1U), place(2U));
    const float2 right = places[1] - places[0];
    const float2 down = places[2] - places[0];
    const float inverse = safe_div(1.0F, wedge(right, down));
    const metal::float2x3 chart((across * down.y - along * right.y) * inverse, (along * right.x - across * down.x) * inverse);
    each(Steps<3U>(), [&](const uint corner) {
        const float3 normal = body.normals != nullptr ? safe_normalize(float3(body.normals[first + corner])) : facing;
        const auto leveled = [&](const float3 tangent) { return tangent - metal::dot(tangent, normal) * normal; };
        vertices[3U * at + corner] = {points[corner], leveled(chart[0]), leveled(chart[1]), places[corner]};
    });
}
