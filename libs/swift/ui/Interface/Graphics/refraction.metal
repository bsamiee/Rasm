#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] half4 refract_layer(float2 position, SwiftUI::Layer layer, float4 lens, float radius, float feather, float bend, float dispersion, float frost) {
    const float2 local = position - lens.xy;
    const float2 offset = metal::abs(local);
    const float2 edges = offset - lens.zw;
    const float edge = metal::max(edges.x, edges.y);
    if (edge >= feather || (bend == 0.0F && dispersion == 0.0F && frost == 0.0F)) {
        return layer.sample(position);
    }
    const float2 corner = offset - (lens.zw - radius);
    const float shorter = metal::min(corner.x, corner.y);
    float distance = edge;
    if (shorter > 0.0F) {
        const float ratio = shorter / metal::max(corner.x, corner.y);
        distance += shorter * (ratio / (1.0F + metal::sqrt(1.0F + ratio * ratio)));
    }
    if (distance >= feather) {
        return layer.sample(position);
    }

    const float rim_width = metal::max(0.5F * metal::min(lens.z, lens.w), feather);
    const float rim = metal::smoothstep(-rim_width, 0.0F, distance);
    const float2 source = position + local * (bend * metal::mix(-0.8F, 1.0F, rim));
    float4 refracted = float4(layer.sample(source));
    if (rim > 0.0F && dispersion != 0.0F) {
        const float2 fringe = (local / metal::max(feather, metal::precise::length(local))) * (dispersion * rim);
        const float4 red = float4(layer.sample(source + fringe));
        const float4 blue = float4(layer.sample(source - fringe));
        refracted.rb = refracted.rb * (1.0F - float2(red.a, blue.a)) + float2(red.r, blue.b) * refracted.a;
    }

    if (frost != 0.0F && refracted.a > 0.0F) {
        const float2 diagonal = float2(frost);
        const float2 antidiagonal = float2(frost, -frost);
        const float4 scattered =
            0.25F * (float4(layer.sample(source + diagonal)) + float4(layer.sample(source - diagonal)) + float4(layer.sample(source + antidiagonal)) + float4(layer.sample(source - antidiagonal)));
        const float blur = 0.32F * frost;
        refracted.rgb = refracted.rgb * (1.0F - scattered.a * blur) + scattered.rgb * (refracted.a * blur);
        refracted.rgb = metal::mix(refracted.rgb, float3(refracted.a), 0.06F * frost);
    }
    return distance <= -feather ? half4(refracted) : half4(metal::mix(float4(layer.sample(position)), refracted, 1.0F - metal::smoothstep(-feather, feather, distance)));
}
