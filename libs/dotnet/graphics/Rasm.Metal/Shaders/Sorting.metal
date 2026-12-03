#include <Blend.h>
#include <Hash.h>
#include <ShaderTypes.h>
#include <Sorting.h>

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void spans(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                      metal::texture2d<float, metal::access::read> input [[texture(1)]],
                      const device SpansParameters& parameters [[buffer(0)]],
                      const uint2 position [[thread_position_in_grid]]) {
    output.write(float4(span_key(parameters, unassociated(input.read(position))), 0.0F, 0.0F), position);
}

[[kernel]] void normal_scores(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                              metal::texture2d<float, metal::access::read> ranks [[texture(1)]],
                              const uint2 position [[thread_position_in_grid]]) {
    const float4 shares = ranks.read(position);
    output.write(float4(normal_quantile(shares.x), normal_quantile(shares.y), normal_quantile(shares.z), normal_quantile(shares.w)), position);
}
