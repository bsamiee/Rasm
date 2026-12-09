#pragma once

#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/noise.h"
#include "metal/shaders/shared/projections.h"
#include "metal/shaders/shared/sampling.h"
#include "metal/shaders/shared/shader_types.h"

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

typedef struct WarpedParameters {
    uint32_t Samples;
} WarpedParameters;

typedef struct WarpSampleParameters {
    packed_float4 Gains;
} WarpSampleParameters;

typedef struct MapParameters {
    CoordinateMapCode Kind;
    SamplingCode Sampling;
    WrapModeCode Across;
    WrapModeCode Down;
    int32_t Reach;
} MapParameters;

typedef struct STMapMapParameters {
    MapParameters Map;
    TableTexture Coordinates;
} STMapMapParameters;

typedef struct OffsetsMapParameters {
    MapParameters Map;
    TableTexture Plane;
    packed_float4x4 Gain;
} OffsetsMapParameters;

typedef struct GradientMapParameters {
    MapParameters Map;
    TableTexture Height;
    packed_float3x2 Gain;
    TableTexture Plane;
} GradientMapParameters;

typedef struct PlanarMapParameters {
    MapParameters Map;
    packed_float4x4 Homography;
} PlanarMapParameters;

typedef struct ReprojectionMapParameters {
    MapParameters Map;
    ProjectionParameters Output;
    ProjectionParameters Input;
    packed_quaternion Turn;
    TableTexture OutputWindow;
    TableTexture InputWindow;
} ReprojectionMapParameters;

typedef struct FittedEdges {
    ProjectionParameters Lens;
} FittedEdges;

typedef struct DisplacementMapParameters {
    MapParameters Map;
    packed_float2 Center;
    DisplacementCode Field;
} DisplacementMapParameters;

typedef struct PolarMapParameters {
    MapParameters Map;
    uint32_t Inverse;
    packed_float2 Center;
} PolarMapParameters;

typedef struct PoseShakeParameters {
    float Rate;
    packed_float2 Amplitude;
    float Rotation;
    float Zoom;
    OctavesParameters Octaves;
    SeedParameters Seed;
} PoseShakeParameters;

typedef struct ShakenMapParameters {
    MapParameters Map;
    PoseShakeParameters Shake;
    float Time;
    packed_float3x2 Motion;
    packed_float3x2 Placed;
} ShakenMapParameters;

typedef struct TwirlParameters {
    float Angle;
    float Radius;
    float Falloff;
    int32_t Arms;
    float ArmOffset;
} TwirlParameters;

typedef struct BulgeParameters {
    float Amount;
    packed_float2 Axes;
    float Radius;
} BulgeParameters;

typedef struct WaveParameters {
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
    SeedParameters Seed;
} WaveParameters;

typedef struct TurbulenceParameters {
    NoiseSourceParameters Source;
    packed_float2 Amount;
    SeedParameters Seed;
} TurbulenceParameters;

typedef struct KaleidoscopeParameters {
    int32_t Count;
    float Rotation;
    float Zoom;
} KaleidoscopeParameters;

typedef struct STMapParameters {
    uint32_t Width;
    uint32_t Height;
} STMapParameters;

typedef struct SurfaceParameters {
    float Scale;
    float Time;
    SeedParameters Seed;
} SurfaceParameters;

typedef struct SurfaceRaindropsParameters {
    SurfaceParameters Surface;
    float Density;
    float Size;
    float Variation;
    float Softness;
    float Lens;
    float Trails;
    float Direction;
    float Fall;
} SurfaceRaindropsParameters;

typedef struct SurfaceFrostedParameters {
    SurfaceParameters Surface;
    OctavesParameters Octaves;
} SurfaceFrostedParameters;

#ifdef __METAL_VERSION__
struct Traced {
    float2 Point;
    float Coverage;
    MapParameters Map;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto turned(const float2 point, const float angle) -> float2 {
    float cosine = 0.0F;
    const float sine = metal::sincos(angle, cosine);
    return point.x * float2(cosine, sine) + point.y * float2(-sine, cosine);
}

inline auto twirled(const TwirlParameters twirl, const float2 offset) -> float2 {
    const float falloff = metal::smoothstep(0.0F, 1.0F, 1.0F - metal::powr(metal::length(offset) / twirl.Radius, 1.0F / twirl.Falloff));
    return turned(offset, twirl.Angle * falloff * (0.5F + 0.5F * metal::cos(float(twirl.Arms) * (metal::atan2(-offset.y, offset.x) - twirl.ArmOffset))));
}

inline auto bulged(const BulgeParameters bulge, const float2 offset) -> float2 {
    const float2 scaled = offset * float2(bulge.Axes);
    const float reach = metal::length(scaled) / bulge.Radius;
    if (!(reach > 0.0F && reach < 1.0F)) {
        return offset;
    }
    const float bent = bulge.Amount >= 0.0F ? metal::mix(reach, 2.0F / M_PI_F * metal::asin(reach), bulge.Amount) : metal::mix(reach, metal::sinpi(reach / 2.0F), -bulge.Amount);
    return offset + scaled * (bent / reach - 1.0F);
}

inline auto waved(const WaveParameters wave, const float2 offset) -> float2 {
    const uint field = seeded(wave.Seed);
    const bool rings = wave.HasRings != 0;
    const float reach = rings ? metal::precise::length(offset) : 0.0F;
    if (rings && reach >= wave.Radius) {
        return offset;
    }
    const float2 spoke = reach > 0.0F ? offset / reach : float2(1.0F, 0.0F);
    const float2 radial = rings ? turned(spoke, -wave.Turn) : float2(0.0F);
    float2 sum = float2(0.0F);
    for (int index = 0; index < wave.Count; ++index) {
        const float4 draw = uniforms(int4(0), branch(field, uint(index)));
        float2 axis = spoke;
        if (!rings) {
            const float heading = wave.Direction + wave.Spread * (float(index) - float(wave.Count - 1) / 2.0F) / float(metal::max(wave.Count - 1, 1));
            float cosine = 0.0F;
            const float sine = metal::sincos(heading, cosine);
            axis = float2(cosine, -sine);
        }
        const float length = metal::mix(wave.Wavelength.x, wave.Wavelength.y, draw.x);
        const float level = metal::mix(wave.Amplitude.x, wave.Amplitude.y, draw.y);
        sum += (rings ? radial : float2(axis.y, -axis.x)) * level * (2.0F * wave_level(wave.Profile, metal::dot(offset, axis) / length + draw.z + wave.Shift) - 1.0F);
    }
    return offset + float2(wave.Amount) * sum * (rings ? 1.0F - reach / wave.Radius : 1.0F) / float(wave.Count);
}

inline auto turbulent(const TurbulenceParameters turbulence, const float2 offset) -> float2 {
    const uint field = seeded(turbulence.Seed);
    const float4 point = float4(offset.x, -offset.y, 0.0F, 0.0F);
    return offset
           + float2(turbulence.Amount)
                 * float2(noise_sample(turbulence.Source, point, branch(field, 0U)).Value - noise_sample(turbulence.Source, point, branch(field, 1U)).Value,
                          noise_sample(turbulence.Source, point, branch(field, 2U)).Value - noise_sample(turbulence.Source, point, branch(field, 3U)).Value);
}

inline auto mirrored(const KaleidoscopeParameters kaleidoscope, const float2 offset) -> float2 {
    const float axis = kaleidoscope.Rotation + M_PI_F / float(kaleidoscope.Count);
    const float period = 2.0F * M_PI_F / float(kaleidoscope.Count);
    const float angle = metal::atan2(-offset.y, offset.x) - axis;
    const float folded_angle = axis - metal::abs(angle - period * metal::rint(angle / period));
    return float2(metal::cos(folded_angle), -metal::sin(folded_angle)) * metal::length(offset) / kaleidoscope.Zoom;
}

inline auto displaced(const device uchar* const field, const DisplacementCode code, const float2 offset) -> float2 {
    switch (code) {
    case DisplacementCodeTwirl:
        return twirled(parameters_of<TwirlParameters>(field), offset);
    case DisplacementCodeBulge:
        return bulged(parameters_of<BulgeParameters>(field), offset);
    case DisplacementCodeWave:
        return waved(parameters_of<WaveParameters>(field), offset);
    case DisplacementCodeTurbulence:
        return turbulent(parameters_of<TurbulenceParameters>(field), offset);
    case DisplacementCodeKaleidoscope:
        return mirrored(parameters_of<KaleidoscopeParameters>(field), offset);
    }
}

inline auto shaken(const ShakenMapParameters parameters, const float2 point, const float2 size) -> float2 {
    const uint field = seeded(parameters.Shake.Seed);
    const float4 time = float4(parameters.Time * parameters.Shake.Rate, 0.0F, 0.0F, 0.0F);
    const float4 channels = float4(fbm(1, time, parameters.Shake.Octaves, branch(field, 0U)),
                                   fbm(1, time, parameters.Shake.Octaves, branch(field, 1U)),
                                   fbm(1, time, parameters.Shake.Octaves, branch(field, 2U)),
                                   fbm(1, time, parameters.Shake.Octaves, branch(field, 3U)));
    const float2 pivot = 0.5F * size;
    const float2 moved = transform(parameters.Motion) * float3(point, 1.0F);
    const float2 steadied =
        turned(moved - float2(parameters.Shake.Amplitude) * metal::min(size.x, size.y) * channels.xy - pivot, parameters.Shake.Rotation * channels.z) / metal::powr(parameters.Shake.Zoom, channels.w);
    return transform(parameters.Placed) * float3(steadied + pivot, 1.0F);
}

inline auto traced(const device uchar* const record, const Traced at, const float2 output, const float2 source) -> Traced {
    const device MapParameters& map = parameters_of<MapParameters>(record);
    switch (map.Kind) {
    case CoordinateMapCodeSTMap: {
        const device STMapMapParameters& st = parameters_of<STMapMapParameters>(record);
        const float4 read = bilinear(st.Coordinates, at.Point * float2(st.Coordinates.get_width(), st.Coordinates.get_height()) / output, WrapModeCodeClamp, WrapModeCodeClamp);
        return {float2(read.x, 1.0F - read.y) * source, at.Coverage * read.w, map};
    }
    case CoordinateMapCodeOffsets: {
        const device OffsetsMapParameters& offsets = parameters_of<OffsetsMapParameters>(record);
        const float4 shift = transform(offsets.Gain) * sampled(offsets.Plane, at.Point, map.Sampling, map.Reach, WrapModeCodeClamp, WrapModeCodeClamp);
        return {at.Point + shift.xy, at.Coverage * shift.w, map};
    }
    case CoordinateMapCodeGradient: {
        const device GradientMapParameters& gradient = parameters_of<GradientMapParameters>(record);
        float2 sobel = float2(0.0F);
        for (int tap = 0; tap < 9; ++tap) {
            const int2 step = int2(tap % 3 - 1, tap / 3 - 1);
            const float2 weight = float2(step) * (2.0F - float2(metal::abs(step.yx)));
            sobel += tap == 4 ? float2(0.0F) : weight * sampled(gradient.Height, at.Point + float2(step), map.Sampling, map.Reach, WrapModeCodeClamp, WrapModeCodeClamp).z;
        }
        const float4 plane = metal::is_null_texture(gradient.Plane) ? float4(0.0F, 0.0F, 0.0F, 1.0F) : sampled(gradient.Plane, at.Point, map.Sampling, map.Reach, WrapModeCodeClamp, WrapModeCodeClamp);
        return {at.Point + plane.xy + transform(gradient.Gain) * float3(sobel, 1.0F), at.Coverage * plane.w, map};
    }
    case CoordinateMapCodeComposed:
        return {at.Point, at.Coverage, map};
    case CoordinateMapCodePlanar: {
        const float4 mapped = transform(parameters_of<PlanarMapParameters>(record).Homography) * float4(at.Point, 0.0F, 1.0F);
        return {mapped.w > 0.0F ? mapped.xy / mapped.w : at.Point, mapped.w > 0.0F ? at.Coverage : 0.0F, map};
    }
    case CoordinateMapCodeReprojection: {
        const device ReprojectionMapParameters& reprojection = parameters_of<ReprojectionMapParameters>(record);
        const Optional<Window> from =
            reprojection.Output.Kind == ProjectionCodeFitted ? fitted_window(reprojection.Output, reprojection.OutputWindow) : Optional<Window>{window_of(reprojection.Output), true};
        const Optional<Window> into =
            reprojection.Input.Kind == ProjectionCodeFitted ? fitted_window(reprojection.Input, reprojection.InputWindow) : Optional<Window>{window_of(reprojection.Input), true};
        if (!from.HasValue || !into.HasValue) {
            return {at.Point, 0.0F, map};
        }
        const Optional<float2> moved = reprojected(reprojection.Output, from.Value, reprojection.Input, into.Value, reprojection.Turn, at.Point);
        return {moved.HasValue ? moved.Value : at.Point, moved.HasValue ? at.Coverage : 0.0F, map};
    }
    case CoordinateMapCodeDisplacement: {
        const device DisplacementMapParameters& displacement = parameters_of<DisplacementMapParameters>(record);
        const float2 center = float2(displacement.Center) * source;
        const float side = metal::min(source.x, source.y);
        return {center + displaced(records_after(displacement), displacement.Field, (at.Point - center) / side) * side, at.Coverage, map};
    }
    case CoordinateMapCodePolar: {
        const device PolarMapParameters& polar = parameters_of<PolarMapParameters>(record);
        const float2 center = float2(polar.Center) * source;
        const float side = metal::min(source.x, source.y);
        const float2 offset = (at.Point - center) / side;
        const float angle = 2.0F * M_PI_F * at.Point.x / source.x;
        return {polar.Inverse != 0 ? float2((M_PI_F + metal::atan2(-offset.x, offset.y)) / (2.0F * M_PI_F), 2.0F * metal::length(offset)) * source
                                   : center + float2(metal::sin(angle), -metal::cos(angle)) * side * at.Point.y / (2.0F * source.y),
                at.Coverage,
                map};
    }
    case CoordinateMapCodeShaken:
        return {shaken(parameters_of<ShakenMapParameters>(record), at.Point, source), at.Coverage, map};
    }
}

inline auto mapped(const device uchar* const first, const device uchar* const end, const float2 pixel, const float2 output, const float2 source) -> Traced {
    Traced at = {pixel, 1.0F, parameters_of<MapParameters>(first)};
    for (const device uchar* record = first; record < end;) {
        const device uchar* const next = next_record(record);
        const float2 size = next < end ? output : source;
        const Traced moved = traced(record, at, output, size);
        if (!metal::all(metal::isfinite(moved.Point)) || !metal::isfinite(moved.Coverage)) {
            return {at.Point, 0.0F, moved.Map};
        }
        const Folded across = bounded(moved.Map.Across, moved.Map.Sampling, moved.Point.x, size.x);
        const Folded down = bounded(moved.Map.Down, moved.Map.Sampling, moved.Point.y, size.y);
        at = {float2(across.Point, down.Point), moved.Coverage * across.Weight * down.Weight, moved.Map};
        record = next;
    }
    return at;
}
#endif
