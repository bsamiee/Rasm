using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Film;
using Rasm.Imaging.Patterns;
using UnitsNet;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Finishing : ProceduralField {
    public sealed record Debanding(Picture Picture, float Radius, float Threshold, float Dither) : Finishing;
    public sealed record Antialiasing(Picture Picture, Option<Picture> Protection, Vector3 Luminance, bool Encoded, float Threshold, int Search) : Finishing;
    public sealed record EncodeGain(Picture Standard, Picture Alternate, GainMap Map, Gamut Gamut) : Finishing;
    public sealed record DecodeGain(Picture Standard, Picture Gain, GainMap Map, float Weight) : Finishing;
    public sealed record Leak(LightLeak Settings, Vector3 Color, float Time, float Exposure) : Finishing;
}
