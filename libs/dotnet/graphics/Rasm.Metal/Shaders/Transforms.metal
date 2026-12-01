#include <metal_stdlib>

// --- [MODELS] --------------------------------------------------------------------------

struct step_header {
    uint stride;
    metal::packed_uint3 reserved;
};

static_assert(sizeof(step_header) == 16, "a step header spans the alignment of its terms");

struct affine_terms {
    metal::float4x4 matrix;
};

struct signal_color_terms {
    float4 color;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename Terms>
auto terms_of(const device uchar* const step) -> const device Terms& {
    return *reinterpret_cast<const device Terms*>(step + sizeof(step_header));
}

}

[[visible]] auto color_run(float4 color, uint2 position, uint2 extent, const device uchar* step) -> float4;

[[stitchable]] auto next_step(const device uchar* const step) -> const device uchar* { return step + reinterpret_cast<const device step_header*>(step)->stride; }

[[stitchable]] auto unpremultiply(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 {
    return color.a > 0.0f && color.a < 1.0f ? float4(color.rgb / color.a, color.a) : color;
}

[[stitchable]] auto premultiply(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 {
    return color.a > 0.0f && color.a < 1.0f ? float4(color.rgb * color.a, color.a) : color;
}

[[stitchable]] auto affine(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4((terms_of<affine_terms>(step).matrix * float4(color.rgb, 1.0f)).rgb, color.a);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void color_program(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                              metal::texture2d<float, metal::access::read> input [[texture(1)]],
                              const device uchar* steps [[buffer(0)]],
                              const uint2 position [[thread_position_in_grid]]) {
    output.write(color_run(input.read(position), position, uint2(output.get_width(), output.get_height()), steps), position);
}

[[kernel]] void signal_color(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant signal_color_terms& terms [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    output.write(terms.color, position);
}
