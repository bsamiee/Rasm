#include <metal_stdlib>

// --- [MODELS] --------------------------------------------------------------------------

struct reference_scene_terms {
    metal::packed_float3 tint;
    float base;
    metal::packed_float2 gradient;
    float rim;
    float vignette;
    float stripes;
    uint blobs;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void reference_scene(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                metal::texture2d<float, metal::access::read> blobs [[texture(1)]],
                                constant reference_scene_terms& terms [[buffer(0)]],
                                const uint2 position [[thread_position_in_grid]]) {
    const float2 point = ((2.0f * float2(position) + 1.0f) / float2(output.get_width(), output.get_height()) - 1.0f) * float2(1.0f, -1.0f);
    float3 light = (terms.base + metal::max(metal::dot(point + 1.0f, float2(terms.gradient)) / 2.0f, 0.0f)) * float3(terms.tint);
    for (uint blob = 0; blob < terms.blobs; ++blob) {
        const float4 shape = blobs.read(uint2(2 * blob, 0));
        light += metal::exp(-metal::distance_squared(point, shape.xy) * shape.z) * shape.w * blobs.read(uint2(2 * blob + 1, 0)).rgb;
    }
    const float banded = terms.stripes > 0.0f && metal::sinpi(point.y * terms.stripes) <= 0.0f ? 0.45f : 1.0f;
    const float radius = metal::length(point);
    const float rimmed = metal::pow(metal::clamp(radius - 0.5f, 0.0f, 1.0f), 1.4f) * terms.rim;
    output.write(float4((light * banded + rimmed) * (1.0f - metal::min(radius * radius, 1.0f) * terms.vignette), 1.0f), position);
}
