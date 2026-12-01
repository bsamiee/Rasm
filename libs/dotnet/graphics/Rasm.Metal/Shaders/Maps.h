#pragma once

#include <Hash.h>
#include <Noise.h>
#include <Projections.h>
#include <Sampling.h>
#include <ShaderTypes.h>

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum CoordinateMapCode {
    CoordinateMapCodeSTMap,
    CoordinateMapCodeOffsets,
    CoordinateMapCodeGradient,
    CoordinateMapCodeComposed,
    CoordinateMapCodePlanar,
    CoordinateMapCodeReprojection,
    CoordinateMapCodeDisplacement,
    CoordinateMapCodePolar,
    CoordinateMapCodeShaken,
} CoordinateMapCode;

typedef enum DisplacementCode {
    DisplacementCodeTwirl,
    DisplacementCodeBulge,
    DisplacementCodeWave,
    DisplacementCodeTurbulence,
    DisplacementCodeKaleidoscope,
} DisplacementCode;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct WarpedTerms {
    uint32_t Samples;
} WarpedTerms;

typedef struct WarpSampleTerms {
    packed_float4 Gains;
} WarpSampleTerms;

typedef struct MapTerms {
    CoordinateMapCode Kind;
    SamplingCode Sampling;
    WrapModeCode Across;
    WrapModeCode Down;
    int32_t Reach;
} MapTerms;

typedef struct STMapMapTerms {
    MapTerms Map;
    TableTexture Coordinates;
} STMapMapTerms;

typedef struct OffsetsMapTerms {
    MapTerms Map;
    TableTexture Plane;
    packed_float4x4 Gain;
} OffsetsMapTerms;

typedef struct GradientMapTerms {
    MapTerms Map;
    TableTexture Height;
    packed_float3x2 Gain;
    TableTexture Plane;
} GradientMapTerms;

typedef struct PlanarMapTerms {
    MapTerms Map;
    packed_float4x4 Homography;
} PlanarMapTerms;

typedef struct ReprojectionMapTerms {
    MapTerms Map;
    ProjectionTerms Output;
    ProjectionTerms Input;
    packed_quaternion Turn;
    TableTexture OutputWindow;
    TableTexture InputWindow;
} ReprojectionMapTerms;

typedef struct DisplacementMapTerms {
    MapTerms Map;
    packed_float2 Center;
    DisplacementCode Field;
} DisplacementMapTerms;

typedef struct PolarMapTerms {
    MapTerms Map;
    uint32_t Inverse;
    packed_float2 Center;
} PolarMapTerms;

typedef struct PoseShakeTerms {
    float Rate;
    packed_float2 Amplitude;
    float Rotation;
    float Zoom;
    OctavesTerms Octaves;
    SeedTerms Seed;
} PoseShakeTerms;

typedef struct ShakenMapTerms {
    MapTerms Map;
    PoseShakeTerms Shake;
    float Time;
    packed_float3x2 Motion;
    packed_float3x2 Placed;
} ShakenMapTerms;

typedef struct TwirlTerms {
    float Angle;
    float Radius;
    float Falloff;
    int32_t Arms;
    float ArmOffset;
} TwirlTerms;

typedef struct BulgeTerms {
    float Amount;
    packed_float2 Axes;
    float Radius;
} BulgeTerms;

typedef struct WaveTerms {
    WaveProfileCode Profile;
    int32_t Count;
    packed_float2 Wavelength;
    packed_float2 Amplitude;
    packed_float2 Amount;
    float Direction;
    float Spread;
    float Shift;
    uint32_t HasRings;
    float Turn;
    float Radius;
    SeedTerms Seed;
} WaveTerms;

typedef struct TurbulenceTerms {
    NoiseSourceTerms Source;
    packed_float2 Amount;
    SeedTerms Seed;
} TurbulenceTerms;

typedef struct KaleidoscopeTerms {
    int32_t Count;
    float Rotation;
    float Zoom;
} KaleidoscopeTerms;

typedef struct STMapTerms {
    uint32_t Width;
    uint32_t Height;
} STMapTerms;

typedef struct SurfaceTerms {
    float Scale;
    float Held;
    SeedTerms Seed;
} SurfaceTerms;

typedef struct SurfaceRaindropsTerms {
    SurfaceTerms Surface;
    float Density;
    float Size;
    float Variation;
    float Softness;
    float Lens;
    float Trails;
    float Direction;
    float Fall;
} SurfaceRaindropsTerms;

typedef struct SurfaceFrostedTerms {
    SurfaceTerms Surface;
    OctavesTerms Octaves;
} SurfaceFrostedTerms;

#ifdef __METAL_VERSION__
struct Traced {
    float2 Point;
    float Coverage;
    MapTerms Map;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto turned(const float2 point, const float angle) -> float2 {
    return float2(point.x * metal::cos(angle) - point.y * metal::sin(angle), point.x * metal::sin(angle) + point.y * metal::cos(angle));
}

inline auto twirled(const TwirlTerms twirl, const float2 offset) -> float2 {
    const float falloff = metal::smoothstep(0.0f, 1.0f, 1.0f - metal::powr(metal::length(offset) / twirl.Radius, 1.0f / twirl.Falloff));
    return turned(offset, twirl.Angle * falloff * (0.5f + 0.5f * metal::cos(float(twirl.Arms) * (metal::atan2(-offset.y, offset.x) - twirl.ArmOffset))));
}

inline auto bulged(const BulgeTerms bulge, const float2 offset) -> float2 {
    const float2 scaled = offset * float2(bulge.Axes);
    const float reach = metal::length(scaled) / bulge.Radius;
    const float bent = bulge.Amount >= 0.0f ? metal::mix(reach, 2.0f / M_PI_F * metal::asin(reach), bulge.Amount) : metal::mix(reach, metal::sinpi(reach / 2.0f), -bulge.Amount);
    return reach > 0.0f && reach < 1.0f ? offset + scaled * (bent / reach - 1.0f) : offset;
}

inline auto waved(const WaveTerms wave, const float2 offset) -> float2 {
    const uint field = seeded(wave.Seed);
    const float turn = wave.HasRings != 0 ? -wave.Turn : -M_PI_F / 2.0f;
    const float reach = wave.HasRings != 0 ? wave.Radius : INFINITY;
    const float2 spoke = metal::all(offset == 0.0f) ? float2(1.0f, 0.0f) : metal::normalize(offset);
    float2 sum = float2(0.0f);
    for (int index = 0; index < wave.Count; ++index) {
        const float4 draw = uniforms(int4(0), branch(field, uint(index)));
        const float heading = wave.Direction + wave.Spread * (float(index) - float(wave.Count - 1) / 2.0f) / float(metal::max(wave.Count - 1, 1));
        const float2 axis = wave.HasRings != 0 ? spoke : float2(metal::cos(heading), -metal::sin(heading));
        const float length = metal::mix(wave.Wavelength.x, wave.Wavelength.y, draw.x);
        const float level = metal::mix(wave.Amplitude.x, wave.Amplitude.y, draw.y);
        sum += turned(axis, turn) * level * (2.0f * wave_level(wave.Profile, metal::dot(offset, axis) / length + draw.z + wave.Shift) - 1.0f);
    }
    return offset + float2(wave.Amount) * sum * metal::max(0.0f, 1.0f - metal::length(offset) / reach) / float(wave.Count);
}

inline auto turbulent(const TurbulenceTerms turbulence, const float2 offset) -> float2 {
    const uint field = seeded(turbulence.Seed);
    const float4 point = float4(offset.x, -offset.y, 0.0f, 0.0f);
    return offset
           + float2(turbulence.Amount)
                 * float2(noise_sample(turbulence.Source, point, branch(field, 0u)).Value - noise_sample(turbulence.Source, point, branch(field, 1u)).Value,
                          noise_sample(turbulence.Source, point, branch(field, 2u)).Value - noise_sample(turbulence.Source, point, branch(field, 3u)).Value);
}

inline auto mirrored(const KaleidoscopeTerms kaleidoscope, const float2 offset) -> float2 {
    const float axis = kaleidoscope.Rotation + M_PI_F / float(kaleidoscope.Count);
    const float period = 2.0f * M_PI_F / float(kaleidoscope.Count);
    const float angle = metal::atan2(-offset.y, offset.x) - axis;
    const float folded_angle = axis - metal::abs(angle - period * metal::rint(angle / period));
    return float2(metal::cos(folded_angle), -metal::sin(folded_angle)) * metal::length(offset) / kaleidoscope.Zoom;
}

inline auto displaced(const device uchar* const field, const DisplacementCode code, const float2 offset) -> float2 {
    switch (code) {
    case DisplacementCodeTwirl:
        return twirled(terms_of<TwirlTerms>(field), offset);
    case DisplacementCodeBulge:
        return bulged(terms_of<BulgeTerms>(field), offset);
    case DisplacementCodeWave:
        return waved(terms_of<WaveTerms>(field), offset);
    case DisplacementCodeTurbulence:
        return turbulent(terms_of<TurbulenceTerms>(field), offset);
    case DisplacementCodeKaleidoscope:
        return mirrored(terms_of<KaleidoscopeTerms>(field), offset);
    }
}

inline auto shaken(const ShakenMapTerms terms, const float2 point, const float2 size) -> float2 {
    const uint field = seeded(terms.Shake.Seed);
    const float4 time = float4(terms.Time * terms.Shake.Rate, 0.0f, 0.0f, 0.0f);
    const float4 channels = float4(fbm(1, time, terms.Shake.Octaves, branch(field, 0u)),
                                   fbm(1, time, terms.Shake.Octaves, branch(field, 1u)),
                                   fbm(1, time, terms.Shake.Octaves, branch(field, 2u)),
                                   fbm(1, time, terms.Shake.Octaves, branch(field, 3u)));
    const float2 pivot = 0.5f * size;
    const float2 moved = transform(terms.Motion) * float3(point, 1.0f);
    const float2 steadied =
        turned(moved - float2(terms.Shake.Amplitude) * metal::min(size.x, size.y) * channels.xy - pivot, terms.Shake.Rotation * channels.z) / metal::powr(terms.Shake.Zoom, channels.w);
    return transform(terms.Placed) * float3(steadied + pivot, 1.0f);
}

inline auto traced(const device uchar* const record, const Traced at, const float2 output, const float2 source) -> Traced {
    const device MapTerms& map = terms_of<MapTerms>(record);
    switch (map.Kind) {
    case CoordinateMapCodeSTMap: {
        const device STMapMapTerms& st = terms_of<STMapMapTerms>(record);
        const float4 read = bilinear(st.Coordinates, at.Point * float2(st.Coordinates.get_width(), st.Coordinates.get_height()) / output, WrapModeCodeClamp, WrapModeCodeClamp);
        return {float2(read.x, 1.0f - read.y) * source, at.Coverage * read.w, map};
    }
    case CoordinateMapCodeOffsets: {
        const device OffsetsMapTerms& offsets = terms_of<OffsetsMapTerms>(record);
        const float4 shift = transform(offsets.Gain) * sampled(offsets.Plane, at.Point, map.Sampling, map.Reach, WrapModeCodeClamp, WrapModeCodeClamp);
        return {at.Point + shift.xy, at.Coverage * shift.w, map};
    }
    case CoordinateMapCodeGradient: {
        const device GradientMapTerms& gradient = terms_of<GradientMapTerms>(record);
        float2 sobel = float2(0.0f);
        for (int tap = 0; tap < 9; ++tap) {
            const int2 step = int2(tap % 3 - 1, tap / 3 - 1);
            const float2 weight = float2(step) * (2.0f - float2(metal::abs(step.yx)));
            sobel += tap == 4 ? float2(0.0f) : weight * sampled(gradient.Height, at.Point + float2(step), map.Sampling, map.Reach, WrapModeCodeClamp, WrapModeCodeClamp).z;
        }
        const float4 plane = metal::is_null_texture(gradient.Plane) ? float4(0.0f, 0.0f, 0.0f, 1.0f) : sampled(gradient.Plane, at.Point, map.Sampling, map.Reach, WrapModeCodeClamp, WrapModeCodeClamp);
        return {at.Point + plane.xy + transform(gradient.Gain) * float3(sobel, 1.0f), at.Coverage * plane.w, map};
    }
    case CoordinateMapCodeComposed:
        return {at.Point, at.Coverage, map};
    case CoordinateMapCodePlanar: {
        const float4 mapped = transform(terms_of<PlanarMapTerms>(record).Homography) * float4(at.Point, 0.0f, 1.0f);
        return {mapped.w > 0.0f ? mapped.xy / mapped.w : at.Point, mapped.w > 0.0f ? at.Coverage : 0.0f, map};
    }
    case CoordinateMapCodeReprojection: {
        const device ReprojectionMapTerms& reprojection = terms_of<ReprojectionMapTerms>(record);
        const Optional<Window> from =
            reprojection.Output.Kind == ProjectionCodeFitted ? fitted_window(reprojection.Output, reprojection.OutputWindow) : Optional<Window>{window_of(reprojection.Output), true};
        const Optional<Window> into =
            reprojection.Input.Kind == ProjectionCodeFitted ? fitted_window(reprojection.Input, reprojection.InputWindow) : Optional<Window>{window_of(reprojection.Input), true};
        const Optional<float2> moved = reprojected(reprojection.Output, from.Value, reprojection.Input, into.Value, reprojection.Turn, at.Point);
        const bool found = from.HasValue && into.HasValue && moved.HasValue;
        return {found ? moved.Value : at.Point, found ? at.Coverage : 0.0f, map};
    }
    case CoordinateMapCodeDisplacement: {
        const device DisplacementMapTerms& displacement = terms_of<DisplacementMapTerms>(record);
        const float2 center = float2(displacement.Center) * source;
        const float side = metal::min(source.x, source.y);
        return {center + displaced(records_after(displacement), displacement.Field, (at.Point - center) / side) * side, at.Coverage, map};
    }
    case CoordinateMapCodePolar: {
        const device PolarMapTerms& polar = terms_of<PolarMapTerms>(record);
        const float2 center = float2(polar.Center) * source;
        const float side = metal::min(source.x, source.y);
        const float2 offset = (at.Point - center) / side;
        const float angle = 2.0f * M_PI_F * at.Point.x / source.x;
        return {polar.Inverse != 0 ? float2((M_PI_F + metal::atan2(-offset.x, offset.y)) / (2.0f * M_PI_F), 2.0f * metal::length(offset)) * source
                                   : center + float2(metal::sin(angle), -metal::cos(angle)) * side * at.Point.y / (2.0f * source.y),
                at.Coverage,
                map};
    }
    case CoordinateMapCodeShaken:
        return {shaken(terms_of<ShakenMapTerms>(record), at.Point, source), at.Coverage, map};
    }
}

inline auto mapped(const device uchar* const first, const device uchar* const end, const float2 pixel, const float2 output, const float2 source) -> Traced {
    Traced at = {pixel, 1.0f, terms_of<MapTerms>(first)};
    for (const device uchar* record = first; record < end; record = next_record(record)) {
        const float2 size = next_record(record) < end ? output : source;
        const Traced moved = traced(record, at, output, size);
        const Folded across = bounded(moved.Map.Across, moved.Map.Sampling, moved.Point.x, size.x);
        const Folded down = bounded(moved.Map.Down, moved.Map.Sampling, moved.Point.y, size.y);
        at = {float2(across.Point, down.Point), moved.Coverage * across.Weight * down.Weight, moved.Map};
    }
    return at;
}
#endif
