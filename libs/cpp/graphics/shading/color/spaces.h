#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shading_color_gamut {
    packed_float3x3 to_xyz MEANING("Columns are the primaries as XYZ under D65");
    packed_float3x3 from_xyz MEANING("Inverse of to_xyz");
} shading_color_gamut;

typedef struct SUBJECT(color) shading_primaries {
    packed_float2 red PARAMETER(parameter_unit_one, -1.0F, 2.0F, "CIE 1931 xy of red alone, 0 for a light of one color") LANES("x", "y") USUAL(0.0F, 0.85F);
    packed_float2 green PARAMETER(parameter_unit_one, -1.0F, 2.0F, "CIE 1931 xy of green alone") LANES("x", "y") USUAL(0.0F, 0.85F);
    packed_float2 blue PARAMETER(parameter_unit_one, -1.0F, 2.0F, "CIE 1931 xy of blue alone") LANES("x", "y") USUAL(0.0F, 0.85F);
    packed_float2 white PARAMETER(parameter_unit_one, -1.0F, 2.0F, "CIE 1931 xy of white, or of the one color") LANES("x", "y") USUAL(0.0F, 0.85F);
} shading_primaries;

typedef enum __attribute__((enum_extensibility(closed))) shading_color_primaries : uint16_t {
    shading_color_primaries_rec709 MEANING("Primaries of Rec.709 and sRGB"),
    shading_color_primaries_display_p3,
    shading_color_primaries_rec2020,
    shading_color_primaries_acescg
} shading_color_primaries;

typedef enum __attribute__((enum_extensibility(closed))) shading_color_transfer : uint16_t { shading_color_transfer_linear, shading_color_transfer_srgb } shading_color_transfer;

typedef struct EQUATABLE shading_color_encoding {
    shading_color_primaries primaries;
    shading_color_transfer transfer;
} shading_color_encoding;

typedef enum __attribute__((enum_extensibility(closed))) shading_color_mixing : uint32_t {
    shading_color_mixing_oklab MEANING("Straight through at even lightness"),
    shading_color_mixing_oklch MEANING("Around the hues at even lightness, the most vivid way"),
    shading_color_mixing_linear MEANING("As lights add"),
    shading_color_mixing_encoded MEANING("On the curve of sRGB, as drawing programs mix stored values, with grayed colors between opposite hues")
} shading_color_mixing;

typedef enum __attribute__((enum_extensibility(closed))) shading_color_alpha : uint32_t {
    shading_color_alpha_premultiplied,
    shading_color_alpha_straight,
    shading_color_alpha_opaque
} shading_color_alpha;

typedef struct shading_color_pixel {
    shading_color_encoding encoding;
    shading_color_alpha alpha;
} shading_color_pixel;

static_assert(sizeof(shading_color_gamut) == 72U && alignof(shading_color_gamut) == 4U && sizeof(shading_primaries) == 32U && alignof(shading_primaries) == 4U);
static_assert(sizeof(shading_color_encoding) == 4U && alignof(shading_color_encoding) == 2U);
static_assert(sizeof(shading_color_pixel) == 8U && alignof(shading_color_pixel) == 4U);

// --- [VALUES] --------------------------------------------------------------------------

PRESET(shading_color_gamut, rec709) = {
    .to_xyz = {.c0 = {0.412390799F, 0.212639006F, 0.0193308187F}, .c1 = {0.357584339F, 0.715168679F, 0.11919478F}, .c2 = {0.180480788F, 0.0721923154F, 0.950532152F}},
    .from_xyz = {.c0 = {3.24096994F, -0.969243636F, 0.0556300797F}, .c1 = {-1.53738318F, 1.8759675F, -0.203976959F}, .c2 = {-0.49861076F, 0.0415550574F, 1.05697151F}}
};
PRESET(shading_color_gamut, display_p3) = {
    .to_xyz = {.c0 = {0.486570949F, 0.228974564F, -3.97207552e-17F}, .c1 = {0.265667693F, 0.691738522F, 0.0451133819F}, .c2 = {0.198217285F, 0.0792869141F, 1.04394437F}},
    .from_xyz = {.c0 = {2.49349691F, -0.82948897F, 0.0358458302F}, .c1 = {-0.931383618F, 1.76266406F, -0.0761723893F}, .c2 = {-0.402710784F, 0.0236246858F, 0.956884524F}}
};
PRESET(shading_color_gamut, rec2020) = {
    .to_xyz = {.c0 = {0.636958048F, 0.262700212F, 4.99410657e-17F}, .c1 = {0.144616904F, 0.677998072F, 0.028072693F}, .c2 = {0.168880975F, 0.0593017165F, 1.06098506F}},
    .from_xyz = {.c0 = {1.71665119F, -0.666684352F, 0.0176398574F}, .c1 = {-0.355670784F, 1.61648124F, -0.0427706133F}, .c2 = {-0.253366281F, 0.0157685458F, 0.942103121F}}
};
PRESET(shading_color_gamut, acescg) = {
    .to_xyz = {.c0 = {0.652237542F, 0.26767218F, -0.00538181577F}, .c1 = {0.128236136F, 0.674339989F, 0.00136906021F}, .c2 = {0.169982249F, 0.0579878311F, 1.09307051F}},
    .from_xyz = {.c0 = {1.66058533F, -0.659926063F, 0.00900256914F}, .c1 = {-0.315295561F, 1.60839147F, -0.00356687639F}, .c2 = {-0.241509328F, 0.0172985947F, 0.913643313F}}
};

CONSTANT packed_float3x3 shading_cones_to_rgb = {
    .c0 = {4.0767416621F, -1.2684380046F, -0.0041960863F}, .c1 = {-3.3077115913F, 2.6097574011F, -0.7034186147F}, .c2 = {0.2309699292F, -0.3413193965F, 1.7076147010F}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WHITES]

static inline packed_float3 shading_transformed(const packed_float3x3 matrix, const packed_float3 color) {
    const packed_float3 moved = {
        matrix.c0.x * color.x + matrix.c1.x * color.y + matrix.c2.x * color.z,
        matrix.c0.y * color.x + matrix.c1.y * color.y + matrix.c2.y * color.z,
        matrix.c0.z * color.x + matrix.c1.z * color.y + matrix.c2.z * color.z
    };
    return moved;
}

static inline packed_float3x3 shading_composed(const packed_float3x3 left, const packed_float3x3 right) {
    const packed_float3x3 product = {.c0 = shading_transformed(left, right.c0), .c1 = shading_transformed(left, right.c1), .c2 = shading_transformed(left, right.c2)};
    return product;
}

MEANING("CAT16 chromatic adaptation matrix in XYZ from one white to another") static inline packed_float3x3 shading_white_matrix(
    const packed_float3 from, const packed_float3 to, const float adaptation) {
    const packed_float3x3 cat16 = {.c0 = {0.401288F, -0.250268F, -0.002079F}, .c1 = {0.650173F, 1.204414F, 0.048952F}, .c2 = {-0.051461F, 0.045854F, 0.953127F}};
    const packed_float3 before = shading_transformed(cat16, from);
    const packed_float3 after = shading_transformed(cat16, to);
    const float level = from.y / to.y;
    const float rx = before.x > 0.0F ? 1.0F + adaptation * (level * after.x / before.x - 1.0F) : 1.0F;
    const float ry = before.y > 0.0F ? 1.0F + adaptation * (level * after.y / before.y - 1.0F) : 1.0F;
    const float rz = before.z > 0.0F ? 1.0F + adaptation * (level * after.z / before.z - 1.0F) : 1.0F;
    const packed_float3x3 scaled = {
        .c0 = {1.86206786F * rx, 0.38752654F * rx, -0.01584150F * rx}, .c1 = {-1.01125463F * ry, 0.62144744F * ry, -0.03412294F * ry}, .c2 = {0.14918678F * rz, -0.00897399F * rz, 1.04996444F * rz}
    };
    return shading_composed(scaled, cat16);
}

MEANING("What a color in XYZ seen beside one white looks like beside another, by CAT16. adaptation is the share of the first white the eye takes for white, 0 to 1. A white one kind of cone does "
        "not see, as that of a sodium line, leaves those cones as they are") static inline packed_float3
shading_white_converted(const packed_float3 xyz, const packed_float3 from, const packed_float3 to, const float adaptation) {
    return shading_transformed(shading_white_matrix(from, to, adaptation), xyz);
}

// --- [PRIMARIES]

static inline packed_float3x3 shading_inverted(const packed_float3x3 matrix) {
    const packed_float3 u = matrix.c0;
    const packed_float3 v = matrix.c1;
    const packed_float3 w = matrix.c2;
    const packed_float3 r = {v.y * w.z - v.z * w.y, v.z * w.x - v.x * w.z, v.x * w.y - v.y * w.x};
    const float scale = 1.0F / (u.x * r.x + u.y * r.y + u.z * r.z);
    const packed_float3x3 inverse = {
        .c0 = {scale * r.x, scale * (w.y * u.z - w.z * u.y), scale * (u.y * v.z - u.z * v.y)},
        .c1 = {scale * r.y, scale * (w.z * u.x - w.x * u.z), scale * (u.z * v.x - u.x * v.z)},
        .c2 = {scale * r.z, scale * (w.x * u.y - w.y * u.x), scale * (u.x * v.y - u.y * v.x)}
    };
    return inverse;
}

MEANING("Light of a chromaticity in XYZ, at a luminance of 1") static inline packed_float3 shading_tristimulus(const packed_float2 chromaticity) {
    const packed_float3 light = {chromaticity.x / chromaticity.y, 1.0F, (1.0F - chromaticity.x - chromaticity.y) / chromaticity.y};
    return light;
}

MEANING("XYZ of three primaries, of which 1 each gives their white at a luminance of 1") static inline packed_float3x3 shading_primary_matrix(const shading_primaries primaries) {
    const packed_float3x3 pure = {.c0 = shading_tristimulus(primaries.red), .c1 = shading_tristimulus(primaries.green), .c2 = shading_tristimulus(primaries.blue)};
    const packed_float3 share = shading_transformed(shading_inverted(pure), shading_tristimulus(primaries.white));
    const packed_float3x3 matrix = {
        .c0 = {share.x * pure.c0.x, share.x, share.x * pure.c0.z}, .c1 = {share.y * pure.c1.x, share.y, share.y * pure.c1.z}, .c2 = {share.z * pure.c2.x, share.z, share.z * pure.c2.z}
    };
    return matrix;
}

MEANING("Gamut of a camera, a grading suite or a display by its published primaries, its white taken to D65 as an eye used to it does") static inline shading_color_gamut shading_gamut(
    const shading_primaries primaries) {
    const packed_float2 day = {0.3127F, 0.329F};
    const packed_float3x3 seen = shading_composed(shading_white_matrix(shading_tristimulus(primaries.white), shading_tristimulus(day), 1.0F), shading_primary_matrix(primaries));
    const shading_color_gamut gamut = {.to_xyz = seen, .from_xyz = shading_inverted(seen)};
    return gamut;
}

MEANING("Gamut of the primaries a picture is stored in") PROPERTY(shading_color_encoding, gamut) static inline shading_color_gamut shading_encoding_gamut(const shading_color_encoding encoding) {
    switch (encoding.primaries) {
    case shading_color_primaries_display_p3:
        return shading_color_gamut_display_p3;
    case shading_color_primaries_rec2020:
        return shading_color_gamut_rec2020;
    case shading_color_primaries_acescg:
        return shading_color_gamut_acescg;
    case shading_color_primaries_rec709:
        break;
    }
    return shading_color_gamut_rec709;
}

// --- [OKLAB]

static inline float shading_oklab_root(const float light) { return SCALAR(copysign)(PRECISE(pow)(SCALAR(fabs)(light), 1.0F / 3.0F), light); }

MEANING("Light three kinds of cone take from linear Rec.709") static inline packed_float3 shading_rgb_to_cones(const packed_float3 rgb) {
    const packed_float3x3 matrix = {.c0 = {0.4122214708F, 0.2119034982F, 0.0883024619F}, .c1 = {0.5363325363F, 0.6806995451F, 0.2817188376F}, .c2 = {0.0514459929F, 0.1073969566F, 0.6299787005F}};
    return shading_transformed(matrix, rgb);
}

MEANING("Cube roots of the light three kinds of cone take from linear Rec.709") static inline packed_float3 shading_oklab_cones(const packed_float3 rgb) {
    const packed_float3 light = shading_rgb_to_cones(rgb);
    const packed_float3 roots = {shading_oklab_root(light.x), shading_oklab_root(light.y), shading_oklab_root(light.z)};
    return roots;
}

static inline packed_float3 shading_oklab_of_cones(const packed_float3 cones) {
    const packed_float3x3 matrix = {.c0 = {0.2104542553F, 1.9779984951F, 0.0259040371F}, .c1 = {0.7936177850F, -2.4285922050F, 0.7827717662F}, .c2 = {-0.0040720468F, 0.4505937099F, -0.8086757660F}};
    return shading_transformed(matrix, cones);
}

static inline packed_float3 shading_rgb_to_oklab(const packed_float3 rgb) {
    const packed_float3 gray = {shading_oklab_root(rgb.x), 0.0F, 0.0F};
    const bool colored = rgb.x < rgb.y || rgb.x > rgb.y || rgb.y < rgb.z || rgb.y > rgb.z;
    return colored ? shading_oklab_of_cones(shading_oklab_cones(rgb)) : gray;
}

static inline packed_float3 shading_cones_of_oklab(const packed_float3 lab) {
    const packed_float3x3 matrix = {.c0 = {1.0F, 1.0F, 1.0F}, .c1 = {0.3963377774F, -0.1055613458F, -0.0894841775F}, .c2 = {0.2158037573F, -0.0638541728F, -1.2914855480F}};
    return shading_transformed(matrix, lab);
}

static inline packed_float3 shading_oklab_to_rgb(const packed_float3 lab) {
    const packed_float3 cones = shading_cones_of_oklab(lab);
    const packed_float3 light = {cones.x * cones.x * cones.x, cones.y * cones.y * cones.y, cones.z * cones.z * cones.z};
    const packed_float3 gray = {light.x, light.x, light.x};
    return lab.y * lab.y + lab.z * lab.z > 0.0F ? shading_transformed(shading_cones_to_rgb, light) : gray;
}

MEANING("Length of the step from one Oklab color to another, with a and b doubled") static inline float shading_oklab_difference(const packed_float3 from, const packed_float3 to) {
    const packed_float3 step = {to.x - from.x, 2.0F * (to.y - from.y), 2.0F * (to.z - from.z)};
    return PRECISE(sqrt)(step.x * step.x + step.y * step.y + step.z * step.z);
}

#ifndef __METAL_VERSION__

// --- [CODES]

static inline float shading_luminance(const packed_float3 rgb) {
    return shading_color_gamut_rec709.to_xyz.c0.y * rgb.x + shading_color_gamut_rec709.to_xyz.c1.y * rgb.y + shading_color_gamut_rec709.to_xyz.c2.y * rgb.z;
}

MEANING("Extended sRGB code for the light of one channel") static inline float shading_srgb_encoded(const float light) {
    const float magnitude = SCALAR(fabs)(light);
    return magnitude > 0.0031308F ? SCALAR(copysign)(SCALAR(fma)(1.055F, PRECISE(pow)(magnitude, 1.0F / 2.4F), -0.055F), light) : 12.92F * light;
}

static inline float shading_srgb_decoded(const float code) {
    const float magnitude = SCALAR(fabs)(code);
    return magnitude > 0.04045F ? SCALAR(copysign)(PRECISE(pow)((magnitude + 0.055F) / 1.055F, 2.4F), code) : code / 12.92F;
}

#else

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float3 rec601_luma_weights(0.299F, 0.587F, 0.114F);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ALPHA]

template <typename T>
static inline auto premultiply(const metal::vec<T, 4> straight, const T coverage = T(1)) -> metal::vec<T, 4> {
    const T alpha = straight.a * coverage;
    return metal::vec<T, 4>(straight.rgb * alpha, alpha);
}

template <typename T>
static inline auto association(const T alpha) -> T {
    return alpha > T(0) && alpha < T(1) ? alpha : T(1);
}

template <typename T>
static inline auto associated(const metal::vec<T, 4> color) -> metal::vec<T, 4> {
    return metal::vec<T, 4>(color.rgb * association(color.a), color.a);
}

template <typename T>
static inline auto unpremultiply(const metal::vec<T, 4> color) -> metal::vec<T, 4> {
    return metal::vec<T, 4>(metal::vec<T, 3>(float3(color.rgb) / float(association(color.a))), color.a);
}

template <typename T, typename Map>
static inline auto map_unpremultiplied(const metal::vec<T, 4> color, const Map map) -> metal::vec<T, 4> {
    const T scale = association(color.a);
    return metal::vec<T, 4>(map(color.rgb / scale) * scale, color.a);
}

static inline auto straight_color(const float4 texel, const shading_color_alpha alpha) -> float4 {
    switch (alpha) {
    case shading_color_alpha_premultiplied:
        return unpremultiply(texel);
    case shading_color_alpha_straight:
        return texel;
    case shading_color_alpha_opaque:
        return float4(texel.rgb, 1.0F);
    }
}

// --- [LEVELS]

static inline auto luminance_weights(const shading_color_gamut gamut = shading_color_gamut_rec709) -> float3 { return float3(gamut.to_xyz.c0.y, gamut.to_xyz.c1.y, gamut.to_xyz.c2.y); }

template <typename T>
static inline auto luminance(const metal::vec<T, 3> light, const float3 weights = luminance_weights()) -> T {
    return metal::dot(light, metal::vec<T, 3>(weights));
}

template <typename T>
static inline auto luminance(const metal::vec<T, 4> color, const float3 weights = luminance_weights()) -> T {
    return luminance(unpremultiply(color).rgb, weights);
}

static inline auto channel_range(const float3 color) -> float2 { return float2(metal::min3(color.r, color.g, color.b), metal::max3(color.r, color.g, color.b)); }

static inline auto chroma(const float3 color) -> float {
    const float2 range = channel_range(color);
    return range.y - range.x;
}

static inline auto component_signal(const float3 code, const float2 shares = rec601_luma_weights.xz) -> float3 {
    const float luma = code.g + metal::dot(code.rb - code.g, shares);
    return float3(luma, code.br - luma);
}

static inline auto component_code(const float3 signal, const float2 shares = rec601_luma_weights.xz) -> float3 {
    return signal.x + float3(signal.z, -metal::dot(shares, signal.zy) / (1.0F - shares.x - shares.y), signal.y);
}

static inline auto bright_light(const float3 color, const float threshold, const float knee) -> float3 {
    const float peak = metal::max3(color.r, color.g, color.b);
    const float bend = metal::min(knee, threshold);
    const float rise = metal::max(bend - metal::abs(peak - threshold), 0.0F);
    const float passed = metal::max(peak - threshold, 0.0F) + (bend > 0.0F ? 0.25F * rise * (rise / bend) : 0.0F);
    return peak > 0.0F && passed > 0.0F ? color * (metal::isinf(peak) ? 1.0F : passed / peak) : float3(0.0F);
}

// --- [HIGHLIGHTS]

static inline auto highlights_raised(const float4 color, const float stops) -> float4 {
    const float peak = safe_div(metal::max3(color.r, color.g, color.b), color.a);
    return float4(color.rgb / (1.0F - (1.0F - metal::exp2(-stops)) * metal::saturate(peak)), color.a);
}

static inline auto highlights_lowered(const float4 color, const float stops) -> float4 {
    const float peak = safe_div(metal::max3(color.r, color.g, color.b), color.a);
    return float4(color.rgb / (1.0F + (1.0F - metal::exp2(-stops)) * metal::clamp(peak, 0.0F, metal::exp2(stops))), color.a);
}

// --- [GAMUT]

static inline auto gamut_conversion(const shading_color_gamut from, const shading_color_gamut to) -> metal::float3x3 { return transform(to.from_xyz) * transform(from.to_xyz); }

static inline auto gamut_converted(const float3 rgb, const shading_color_encoding from, const shading_color_encoding to) -> float3 {
    return from.primaries == to.primaries ? rgb : transform(shading_encoding_gamut(to).from_xyz) * (transform(shading_encoding_gamut(from).to_xyz) * rgb);
}

static inline auto white_conversion(const float3 from, const float3 to = float3(1.0F), const float adaptation = 1.0F, const shading_color_gamut gamut = shading_color_gamut_rec709) -> metal::float3x3 {
    const metal::float3x3 to_xyz = transform(gamut.to_xyz);
    return transform(gamut.from_xyz) * transform(shading_white_matrix(packed_float3(to_xyz * from), packed_float3(to_xyz * to), adaptation)) * to_xyz;
}

// --- [TRANSFER]

static inline auto srgb_encoded(const float3 linear) -> float3 {
    const float3 magnitude = metal::abs(linear);
    const float3 upper = metal::fma(float3(1.055F), metal::precise::powr(magnitude, float3(1.0F / 2.4F)), float3(-0.055F));
    return metal::copysign(metal::select(12.92F * magnitude, upper, magnitude > 0.0031308F), linear);
}

static inline auto srgb_decoded(const float3 encoded) -> float3 {
    const float3 magnitude = metal::abs(encoded);
    const float3 upper = metal::precise::powr((magnitude + 0.055F) * (1.0F / 1.055F), float3(2.4F));
    return metal::copysign(metal::select(magnitude * (1.0F / 12.92F), upper, magnitude > 0.04045F), encoded);
}

static inline auto transfer_encoded(const float3 linear, const shading_color_encoding encoding) -> float3 { return encoding.transfer == shading_color_transfer_srgb ? srgb_encoded(linear) : linear; }

static inline auto transfer_decoded(const float3 encoded, const shading_color_encoding encoding) -> float3 {
    return encoding.transfer == shading_color_transfer_srgb ? srgb_decoded(encoded) : encoded;
}

// --- [ENCODING]

static inline auto operator==(const shading_color_encoding a, const shading_color_encoding b) -> bool { return a.primaries == b.primaries && a.transfer == b.transfer; }

static inline auto encoding_converted(const float3 rgb, const shading_color_encoding from, const shading_color_encoding to) -> float3 {
    return from == to ? rgb : transfer_encoded(gamut_converted(transfer_decoded(rgb, from), from, to), to);
}

static inline auto display_encoded(const float3 rgb, const shading_color_encoding encoding) -> float3 { return encoding_converted(rgb, {}, encoding); }

static inline auto display_decoded(const float3 rgb, const shading_color_encoding encoding) -> float3 { return encoding_converted(rgb, encoding, {}); }

template <typename Map>
static inline auto pixel_mapped(const float4 pixel, const shading_color_alpha from, const shading_color_alpha to, const bool scales, const Map map) -> float4 {
    const bool opaque = from == shading_color_alpha_opaque || to == shading_color_alpha_opaque;
    const bool divides = from == shading_color_alpha_premultiplied && (to == shading_color_alpha_straight || !scales);
    const bool multiplies = to == shading_color_alpha_premultiplied && (from == shading_color_alpha_straight || !scales);
    const float coverage = association(pixel.a);
    const float3 color = map(divides && !opaque ? pixel.rgb / coverage : pixel.rgb);
    return opaque ? float4(color, 1.0F) : float4(multiplies ? color * (from == shading_color_alpha_straight ? pixel.a : coverage) : color, pixel.a);
}

static inline auto pixel_converted(const float4 pixel, const shading_color_pixel from, const shading_color_pixel to) -> float4 {
    const bool linear = from.encoding.transfer == shading_color_transfer_linear && to.encoding.transfer == shading_color_transfer_linear;
    return pixel_mapped(pixel, from.alpha, to.alpha, from.encoding == to.encoding || linear, [&](const float3 rgb) { return encoding_converted(rgb, from.encoding, to.encoding); });
}

static inline auto transfer_decoded(const float4 pixel, const shading_color_pixel stored, const shading_color_alpha to = shading_color_alpha_premultiplied) -> float4 {
    return pixel_converted(pixel, stored, {{stored.encoding.primaries, shading_color_transfer_linear}, to});
}

static inline auto transfer_decoded(const float4 color, const shading_color_encoding encoding) -> float4 { return transfer_decoded(color, {encoding, shading_color_alpha_premultiplied}); }

static inline auto display_encoded(const float4 color, const shading_color_pixel stored) -> float4 { return pixel_converted(color, {{}, shading_color_alpha_premultiplied}, stored); }

static inline auto display_decoded(const float4 pixel, const shading_color_pixel stored) -> float4 { return pixel_converted(pixel, stored, {{}, shading_color_alpha_premultiplied}); }

static inline auto display_encoded(const float4 color, const shading_color_encoding encoding) -> float4 { return display_encoded(color, {encoding, shading_color_alpha_premultiplied}); }

static inline auto display_decoded(const float4 color, const shading_color_encoding encoding) -> float4 { return display_decoded(color, {encoding, shading_color_alpha_premultiplied}); }

static inline auto display_codes(const float4 pixel, const shading_color_pixel stored) -> float4 {
    return pixel_converted(pixel, stored, {{stored.encoding.primaries, shading_color_transfer_srgb}, shading_color_alpha_premultiplied});
}

static inline auto from_display_codes(const float4 codes, const shading_color_pixel stored) -> float4 {
    return pixel_converted(codes, {{stored.encoding.primaries, shading_color_transfer_srgb}, shading_color_alpha_premultiplied}, stored);
}

// --- [PERCEPTION]

static inline auto rgb_to_cones(const float3 rgb) -> float3 { return float3(shading_rgb_to_cones(packed_float3(rgb))); }

static inline auto rgb_to_oklab(const float3 rgb) -> float3 { return float3(shading_rgb_to_oklab(packed_float3(rgb))); }

static inline auto oklab_to_rgb(const float3 lab) -> float3 { return float3(shading_oklab_to_rgb(packed_float3(lab))); }

static inline auto rgb_to_oklab(const float3 rgb, const shading_color_gamut gamut) -> float3 { return rgb_to_oklab(gamut_conversion(gamut, shading_color_gamut_rec709) * rgb); }

static inline auto oklab_to_rgb(const float3 lab, const shading_color_gamut gamut) -> float3 { return gamut_conversion(shading_color_gamut_rec709, gamut) * oklab_to_rgb(lab); }

static inline auto gamut_share(const float3 lab, const shading_color_gamut gamut, const float peak) -> float {
    const metal::float3x3 to_target = gamut_conversion(shading_color_gamut_rec709, gamut) * transform(shading_cones_to_rgb);
    const float3 delta(shading_cones_of_oklab({0.0F, lab.y, lab.z}));
    return bisected<12U>(Bisection<float>{0.0F, 1.0F}, [&](const float further) {
        const float3 cones = metal::fma(float3(further), delta, float3(lab.x));
        const float3 light = to_target * (cones * cones * cones);
        return metal::all(light >= 0.0F && light <= peak);
    }).before;
}

static inline auto gamut_mapped(
    const float3 rgb, const shading_color_gamut source = shading_color_gamut_rec709, const shading_color_gamut target = shading_color_gamut_rec709, const float peak = INFINITY) -> float3 {
    const float3 held = gamut_conversion(source, target) * rgb;
    const float3 magnitude = metal::abs(held);
    const float rounding = float(CHAR_BIT) * FLT_EPSILON * metal::max3(magnitude.r, magnitude.g, magnitude.b);
    const auto desaturated = [&] {
        const float3 lab = rgb_to_oklab(rgb, source);
        const float3 light(metal::clamp(lab.x, 0.0F, metal::precise::powr(peak, 1.0F / 3.0F)), lab.yz);
        return oklab_to_rgb(float3(light.x, gamut_share(light, target, peak) * light.yz), target);
    };
    return metal::clamp(metal::all(held >= -rounding && held <= peak + rounding) ? held : desaturated(), 0.0F, peak);
}

MEANING("Linear light in the space its colors mix in") static inline auto mixing_entered(const float3 light, const shading_color_mixing mixing) -> float3 {
    switch (mixing) {
    case shading_color_mixing_oklab:
    case shading_color_mixing_oklch:
        return rgb_to_oklab(light);
    case shading_color_mixing_linear:
        return light;
    case shading_color_mixing_encoded:
        return srgb_encoded(light);
    }
}

static inline auto mixing_left(const float3 mixed, const shading_color_mixing mixing) -> float3 {
    switch (mixing) {
    case shading_color_mixing_oklab:
    case shading_color_mixing_oklch:
        return oklab_to_rgb(mixed);
    case shading_color_mixing_linear:
        return mixed;
    case shading_color_mixing_encoded:
        return srgb_decoded(mixed);
    }
}

MEANING("Straight color a share of the way between two") static inline auto color_mixed(const float4 from, const float4 to, const float amount, const shading_color_mixing mixing) -> float4 {
    const auto blended = [&] {
        const float2 ratio(1.0F - amount, amount);
        const float2 coverage = ratio * float2(from.a, to.a);
        const float opacity = from.a == to.a ? from.a : coverage.x + coverage.y;
        const float2 weights = from.a != to.a && opacity > 0.0F ? coverage / opacity : ratio;
        const float3 start = mixing_entered(from.rgb, mixing);
        const float3 end = mixing_entered(to.rgb, mixing);
        const auto polar = [&] {
            const float2 radius(metal::length(start.yz), metal::length(end.yz));
            const float2 chroma = metal::select(float2(0.0F), radius, radius > 1e-5F);
            const float2 first = safe_div(start.yz, float2(chroma.x));
            const float2 last = safe_div(end.yz, float2(chroma.y));
            const auto turned = [&] { return rotation(amount * metal::precise::atan2(wedge(first, last), metal::dot(first, last))) * first; };
            const float2 axis = chroma.x == 0.0F ? last : chroma.y == 0.0F ? first : turned();
            return float3(metal::dot(float2(start.x, end.x), weights), metal::dot(chroma, weights) * axis);
        };
        const float3 mixed = mixing == shading_color_mixing_oklch ? polar() : weights.x * start + weights.y * end;
        return float4(mixing_left(mixed, mixing), opacity);
    };
    return amount == 0.0F ? from : amount == 1.0F ? to : blended();
}

static inline auto oklch_mix(const float4 from, const float4 to, const float amount) -> float4 { return color_mixed(from, to, amount, shading_color_mixing_oklch); }

// --- [QUANTIZATION]

template <typename Decode>
static inline auto quantized(const float3 code, const float levels, const float3 lift, const thread Decode& decode) -> float3 {
    const float3 scaled = metal::saturate(code) * levels;
    const float3 below = metal::min(metal::floor(scaled), metal::max(levels - 1.0F, 0.0F));
    const float3 darker = decode(below / levels);
    const float3 share = safe_div(decode(scaled / levels) - darker, decode((below + 1.0F) / levels) - darker);
    return metal::clamp(metal::floor(below + share + 0.5F + lift), 0.0F, levels) / levels;
}

template <typename Decode>
static inline auto quantized(const float4 color, const float levels, const float3 lift, const thread Decode& decode) -> float4 {
    return float4(metal::select(color.rgb, metal::min(quantized(color.rgb, levels, lift, decode), color.a), color.rgb >= 0.0F && color.rgb <= color.a), color.a);
}

#endif
