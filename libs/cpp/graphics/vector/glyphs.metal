#include <metal_stdlib>

#include "glyphs.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/bezier.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"
#include "paths.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Glyph_vertex_out {
    float4 position [[position]];
    float2 local;
    uint glyph [[flat]];
};

struct Channel_distances {
    float3 exact;
    float3 extended;

    auto farthest() const -> float { return metal::sqrt(metal::max3(exact.x, exact.y, exact.z)); }

    auto nearer(const Quadratic_curve arc, const uint channels) const -> Channel_distances {
        constexpr float tie = 0x1p-17F;
        const float distance = metal::length_squared(arc.closest(float2(0.0F)).offset);
        const float2 chord = arc.end - arc.start;
        const auto tangent = [&](const float2 along) { return metal::any(along != 0.0F) ? along : chord; };
        const float2 leaving = tangent(arc.control - arc.start);
        const float2 arriving = tangent(arc.end - arc.control);
        const float2 sides(wedge(leaving, arc.start), wedge(arriving, arc.end));
        const float2 lines = safe_div(sides * sides, float2(metal::length_squared(leaving), metal::length_squared(arriving)));
        const float2 ends(metal::length_squared(arc.start), metal::length_squared(arc.end));
        const bool2 past = bool2(metal::dot(leaving, arc.start) > 0.0F, metal::dot(arriving, arc.end) < 0.0F) && ends <= distance * (1.0F + tie);
        const float2 beyond = metal::select(float2(distance), lines, past);
        const float reach = metal::min(beyond.x, beyond.y);
        const bool3 closer = distance < exact * (1.0F - tie) || (distance <= exact * (1.0F + tie) && reach > extended);
        const bool3 taken = bool3(channels & uint3(1U, 2U, 4U)) && closer;
        return {metal::select(exact, float3(distance), taken), metal::select(extended, float3(reach), taken)};
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[vertex]] auto vector_glyph_vertex(const device vector_glyph* const glyphs [[buffer(0)]],
    const device vector_glyph_set* const set [[buffer(1)]],
    const device vector_glyph_picture* const pictures [[buffer(2)]],
    constant packed_float2& viewport [[buffer(3)]],
    const uint corner [[vertex_id]],
    const uint instance [[instance_id]]) -> Glyph_vertex_out {
    const vector_glyph glyph = glyphs[instance];
    const float4 bounds(glyph.outline != vector_none ? Glyph_outlines{set}.outlines()[glyph.outline].bounds : pictures[glyph.picture].bounds);
    const metal::float4x4 placed = transform(glyph.transform);
    const metal::float3x3 plane(placed[0].xyw, placed[1].xyw, placed[3].xyw);
    const metal::float3x3 back = metal::transpose(metal::float3x3(metal::cross(plane[1], plane[2]), metal::cross(plane[2], plane[0]), metal::cross(plane[0], plane[1])));
    const float2 pixel = 2.0F / float2(viewport);
    const float2 reach = pixel * (1.0F + glyph.weight + metal::abs(float2(glyph.blur)));

    struct Extent {
        float2 low;
        float2 high;
        bool ahead;
    };

    const Extent extent = fold(Steps<16U>(), Extent{float2(INFINITY), float2(-INFINITY), true}, [&](const uint index, const Extent held) {
        const float3 clip = plane * float3(bounds.xy + quad_corner(index % 4U) * bounds.zw, 1.0F);
        const float3 local = back * (clip + float3((2.0F * quad_corner(index / 4U) - 1.0F) * reach * clip.z, 0.0F));
        const float2 at = local.xy / local.z;
        return Extent{metal::min(held.low, at), metal::max(held.high, at), held.ahead && clip.z > 0.0F};
    });
    const float2 share = quad_corner(corner);
    const bool framed = extent.ahead && present(extent.low) && present(extent.high);
    const float2 local = framed ? metal::mix(extent.low, extent.high, share) : bounds.xy + share * bounds.zw;
    const float4 clip = placed * float4(local, 0.0F, 1.0F);
    const float2 aside = float2(1.0F, -1.0F) * float2(glyph.shift) * pixel;
    return {float4(clip.xy + clip.w * aside, clip.zw), local, instance};
}

[[fragment]] auto vector_glyph_fragment(const Glyph_vertex_out input [[stage_in]],
    const device vector_glyph* const glyphs [[buffer(0)]],
    const device vector_glyph_set* const set [[buffer(1)]],
    const device vector_glyph_picture* const pictures [[buffer(2)]],
    const device half4* const texels [[buffer(3)]]) -> float4 {
    const Glyph_footprint pixel = Glyph_footprint::of(input.local, input.position.w);
    const vector_glyph glyph = glyphs[input.glyph];
    const float2 blur(glyph.blur);
    const float opacity = glyph.color.w * reveal_opacity(input.position.xy, glyph.shown, glyph.grain, glyph.softness);
    const auto outlined = [&] {
        const float covered = pixel.valid() ? Glyph_outlines{set}.coverage(glyph.outline, pixel, blur, glyph.weight) : 0.0F;
        return covered * float4(float4(glyph.color).rgb, 1.0F);
    };
    const auto pictured = [&] {
        const Glyph_picture picture{texels, pictures[glyph.picture]};
        const float reach = metal::max(blur.x, blur.y);
        const float2 moving = float2(blur.x >= blur.y, blur.y > blur.x);
        const auto sample = [&](const float2 offset) { return picture(input.local + pixel.sides * offset); };
        const float4 color = swept([&](const float shift) { return sample(shift * moving); }, reach);
        const auto strengthened = [&] {
            const float2 step(glyph.weight, 0.0F);
            const float4 grown = swept(
                [&](const float shift) {
                    const float2 at = shift * moving;
                    return 0.25F * (sample(at + step) + sample(at - step) + sample(at + step.yx) + sample(at - step.yx));
                },
                reach);
            return grown.a > color.a ? grown : color;
        };
        return glyph.weight > 0.0F ? strengthened() : color;
    };
    return opacity > 0.0F ? opacity * (glyph.outline != vector_none ? outlined() : pictured()) : float4(0.0F);
}

[[kernel]] void vector_multichannel_distance(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const device uchar* const trees [[buffer(0)]],
    const device uint* const offsets [[buffer(1)]],
    constant vector_distance_atlas& atlas [[buffer(2)]]) {
    const uint3 place = grid_index();
    const Path_tree tree{reinterpret_cast<const device field_tree*>(trees + offsets[place.z])};
    const float2 at = graphics::shading::sample_position(uint2(place.x, atlas.tile.y - 1U - place.y));
    const auto arc_of = [&](const field_tree_leaf leaf) { return Quadratic_curve{float3(leaf.start).xy - at, float3(leaf.control).xy - at, float3(leaf.end).xy - at}; };
    const auto beside = [&](const device field_tree_node& node) {
        return metal::select(float4(INFINITY), float4(0.0F), float4(node.high[0]) >= at.x && float4(node.low[1]) <= at.y && float4(node.high[1]) >= at.y);
    };
    const int winding = tree.walked(0, beside, [](const int) { return 1.0F; }, [&](const field_tree_leaf leaf, const uint, const int sum) { return sum + arc_of(leaf).winding(float2(0.0F)); });
    const Channel_distances nearest = tree.walked(
        Channel_distances{float3(INFINITY), float3(-1.0F)},
        [&](const device field_tree_node& node) { return tree.apart(node, float3(at, 0.0F)); },
        [](const Channel_distances held) { return (1.0F + 0x1p-16F) * held.farthest(); },
        [&](const field_tree_leaf leaf, const uint, const Channel_distances held) { return held.nearer(arc_of(leaf), leaf.source); });
    const float exact = metal::min3(nearest.exact.x, nearest.exact.y, nearest.exact.z);
    const float4 squared(metal::select(float3(exact), nearest.extended, nearest.extended >= 0.0F), exact);
    const float4 distance = tree.held->leaf_count > 0U ? (winding == 0 ? 1.0F : -1.0F) * metal::sqrt(squared) : float4(atlas.reach);
    output.write(metal::clamp(distance, -atlas.reach, atlas.reach), uint2(place.z % atlas.columns, place.z / atlas.columns) * atlas.tile + place.xy);
}
