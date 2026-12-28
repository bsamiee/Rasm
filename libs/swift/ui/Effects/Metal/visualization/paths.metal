#include <metal_stdlib>

#include "graphics/effects/visualization.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/primitives.h"
#include "graphics/vector/media.h"
#include "visualization.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint resolving = ~0U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Stroke_vertex {
    float4 position [[position]];
    float4 start [[flat]];
    float4 end [[flat]];
    uint track [[flat]];
    bool resolves [[flat]];
};

struct Stroke_coverage {
    float4 color [[color(0)]];
    half2 marks [[color(1)]];
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[vertex]] auto stroke_vertex(const device shader_stroke_track* const tracks [[buffer(0)]],
    const device shader_stroke_vertex* const vertices [[buffer(1)]],
    const device shader_stroke_piece* const pieces [[buffer(2)]],
    constant float2& viewport [[buffer(3)]],
    const uint corner [[vertex_id]],
    const uint index [[instance_id]]) -> Stroke_vertex {
    const shader_stroke_piece piece = pieces[index];
    const device shader_stroke_track& track = tracks[piece.track];
    const float2 side = quad_corner(corner);
    const auto segment = [&] {
        const uint last = track.vertices.y - 1U;
        const float shown = vertices[last].along * track.progress;
        const shader_stroke_vertex start = vertices[piece.vertex_index];
        const shader_stroke_vertex end = vertices[metal::min(piece.vertex_index + 1U, last)];
        const float4 from(start.at, start.radius, start.along);
        const float4 tip = metal::mix(from, float4(end.at, end.radius, end.along), metal::saturate(safe_div(shown - start.along, end.along - start.along)));
        const float2 at = segment_corner(from.xy, tip.xy, metal::max(from.z, tip.z) + 1.0F, side);
        const bool drawn = track.progress > 0.0F && (piece.vertex_index == last || start.along < shown);
        return Stroke_vertex{drawn ? clip_position(at, viewport) : outside_clip, from, tip, piece.track, false};
    };
    return piece.vertex_index == resolving ? Stroke_vertex{clip_position(track.origin + side * track.size, viewport), float4(0.0F), float4(0.0F), piece.track, true} : segment();
}

[[fragment]] auto stroke_fragment(const Stroke_vertex input [[stage_in]],
    const Stroke_coverage held,
    const device shader_stroke_track* const tracks [[buffer(0)]],
    const device shader_stroke_vertex* const vertices [[buffer(1)]],
    const device vector_medium* const media [[buffer(2)]],
    constant vector_page& page [[buffer(3)]],
    const metal::texture2d<float> heights [[texture(0)]]) -> Stroke_coverage {
    const device shader_stroke_track& track = tracks[input.track];
    const float2 at = input.position.xy;
    const auto accumulated = [&] {
        const float2 chord = input.end.xy - input.start.xy;
        const float share = metal::saturate(safe_div(metal::dot(at - input.start.xy, chord), metal::length_squared(chord)));
        const float2 reached = metal::mix(input.start.zw, input.end.zw, share);
        const float area = Shape_contour::of(capsule(input.start.xy, input.end.xy, input.start.z, input.end.z), at).area();
        const auto pigmented = [&] {
            const vector_page sheet = page;
            const vector_medium medium = media[input.track];
            const float2 heading = safe_normalize(chord);
            const float whole = track.progress * vertices[track.vertices.y - 1U].along;
            const float3 reach = sheet.unit * float3(reached.y, whole - reached.y, reached.x);
            const Pen_place pen{
                {sheet.unit * at, metal::float2x2(sheet.unit)},
                reach.x,
                reach.y,
                sheet.unit * wedge(heading, at - input.start.xy),
                reach.z,
                metal::any(heading != 0.0F) ? metal::precise::atan2(heading.y, heading.x) : 0.0F,
                reached.x / track.pressure_radius,
                track.tilt,
                medium.speed
            };
            const Page_place flat = sheet.at(float3(at, 0.0F), float3(1.0F, 0.0F, 0.0F), float3(0.0F, 1.0F, 0.0F));
            return area * medium.hidden(medium.laid(sheet, pen, flat, input.track, heights));
        };
        const auto pulsed = [&] {
            const float2 heading = metal::abs(safe_normalize(chord));
            const float window = metal::max(heading.x + heading.y, track.pulse_feather) / track.spacing;
            const float length = track.pulse_length / track.spacing;
            return area * shading::periodic_area(track.pulse_phase / track.spacing - 0.5F * length, length, reached.y / track.spacing, window);
        };
        const half2 marks(half(track.pressure_radius > 0.0F && area > 0.0F ? pigmented() : area), half(track.pulse_length > 0.0F ? pulsed() : 0.0F));
        return Stroke_coverage{held.color, metal::max(held.marks, marks)};
    };
    const auto resolved = [&] {
        const uint2 span = track.vertices;
        const float2 arrow = track.arrow;
        const bool pointed = span.y > span.x + 1U && metal::all(arrow > 0.0F);
        const float2 end = vertices[span.y - 1U].at;
        const auto arrowed = [&] {
            const float2 along = safe_normalize(end - vertices[span.y - 2U].at);
            const metal::float2x2 frame(float2(-along.y, along.x), along);
            const float2 local = (at - end) * frame + arrow * float2(track.arrow_apex, 1.0F);
            return Shape_contour::of(triangle(arrow, track.arrow_apex, 0.0F), local).turned(frame).area();
        };
        const float reach = metal::length(2.0F * arrow) + 1.0F;
        const float tip = pointed && metal::distance_squared(at, end) < reach * reach ? arrowed() : 0.0F;
        const float4 line = premultiply(track.color, metal::max(float(held.marks.x), tip));
        return Stroke_coverage{blend_normal_premul(held.color, blend_normal_premul(line, premultiply(track.highlight, float(held.marks.y)))), half2(0.0H)};
    };
    return input.resolves ? resolved() : accumulated();
}
