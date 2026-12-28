#include <metal_stdlib>

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void field_zero(metal::texture2d<float, metal::access::write> output [[texture(0)]], const uint2 gid [[thread_position_in_grid]]) { output.write(float4(0.0F), gid); }

[[kernel]] void field_copy(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]], const uint2 gid [[thread_position_in_grid]]) {
    output.write(input.read(gid), gid);
}
