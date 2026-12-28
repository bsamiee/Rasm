using System.ComponentModel.DataAnnotations;
using System.Drawing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;
using UnitsNet.Units;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ViewportEffects {
    public Option<Color> FadeColor { get; init => field = value.Unnamed(); }
    [Range(0d, 1d), Unit(RatioUnit.DecimalFraction)] public Option<float> Fade { get; init; }
    [Range(0d, 1d), Unit(RatioUnit.DecimalFraction)] public Option<float> Dither { get; init; }
    public Option<float> HatchStrength { get; init; }
    public Option<float> HatchPixels { get; init; }

    internal static ViewportEffects Read(DisplayPipelineAttributes attributes) {
        attributes.GetColorFadeEffect(out Color color, out float fade);
        attributes.GetDiagonalHatchEffect(out float strength, out float width);
        return new() { FadeColor = color, Fade = fade, Dither = attributes.GetDitherTransparencyEffect(), HatchStrength = strength, HatchPixels = width };
    }

    internal void Apply(DisplayPipelineAttributes attributes) {
        ViewportEffects held = Read(attributes);
        (from color in FadeColor || held.FadeColor
         from amount in Fade || held.Fade
         where FadeColor.IsSome || Fade.IsSome
         select (Color: color, Amount: amount)).Iter(fade => attributes.SetColorFadeEffect(in fade.Color, in fade.Amount));
        Dither.Iter(amount => attributes.SetDitherTransparencyEffect(in amount));
        (from strength in HatchStrength || held.HatchStrength
         from width in HatchPixels || held.HatchPixels
         where HatchStrength.IsSome || HatchPixels.IsSome
         select (Strength: strength, Width: width)).Iter(hatch => attributes.SetDiagonalHatchEffect(in hatch.Strength, in hatch.Width));
    }
}

public enum ViewportDynamicRange {
    Standard,
    Float16,
    Float32,
}

public sealed record ViewportRendering {
    public Option<Guid> Renderer { get; init; }
    public Option<int> Passes { get; init; }
    public Option<bool> ProgressBar { get; init; }
    public Option<ViewportDynamicRange> DynamicRange { get; init; }
    public Option<double> SsaoRadiusMultiplier { get; init; }
    public Option<bool> CustomRenderMeshes { get; init; }
    public Option<bool> PostGamma { get; init; }
    public Option<bool> SurfaceColor { get; init; }
}

public sealed record ViewportContours {
    public Option<bool> Enabled { get; init; }
    public Option<IsoDrawMode> Mode { get; init; }
    public Option<int> Frequency { get; init; }
    public Option<Seq<Color>> Bands { get; init => field = value.Map(static colors => colors.Map(static color => color.Unnamed()).Strict()); }
    public Option<Color> GapColor { get; init => field = value.Unnamed(); }
    public Option<double> GapSize { get; init; }
    public Option<bool> DiscardGap { get; init; }
    public Option<double> Falloff { get; init; }
    [Unit(AngleUnit.Radian)] public Option<double> RotationRadians { get; init; }
    public Option<Point3d> Point { get; init; }
    public Option<Vector3d> Direction { get; init; }

    internal static ViewportContours Read(IsoDrawEffect effect)
        => new() {
            Enabled = true, Mode = effect.DrawMode, Frequency = effect.Frequency, Bands = toSeq(Enumerable.Range(0, effect.UsedBandColorCount).Select(effect.GetBandColor)).Strict(),
            GapColor = effect.GapColor, GapSize = effect.GapSize, DiscardGap = effect.DiscardGap, Falloff = effect.Falloff, RotationRadians = effect.RotationRadians,
            Point = effect.Point, Direction = effect.Direction,
        };

    internal static ViewportContours Read(rhino_mode_iso effect)
        => new() {
            Enabled = true, Mode = (IsoDrawMode)effect.mode, Frequency = effect.frequency, Bands = toSeq(effect.bands[..effect.used_band_count].ToArray()).Map(Native.Argb).Strict(),
            GapColor = Native.Argb(effect.gap_color), GapSize = effect.gap_size, DiscardGap = Some<bool>(effect.discard_gap), Falloff = effect.falloff,
            RotationRadians = effect.rotation_radians, Point = effect.point, Direction = effect.direction,
        };

    internal rhino_mode_iso Lowered() {
        ReadOnlySpan<rhino_color> colors = [.. Bands.IfNone([]).Map(Native.Argb)];
        rhino_mode_iso effect = new() {
            mode = (int)Mode.IfNone(default(IsoDrawMode)), frequency = Frequency.IfNone(0), used_band_count = colors.Length, gap_color = Native.Argb(GapColor.IfNone(Color.Empty)),
            gap_size = GapSize.IfNone(0d), discard_gap = DiscardGap.IfNone(noneValue: false), falloff = Falloff.IfNone(0d),
            rotation_radians = RotationRadians.IfNone(0d), point = Point.IfNone(Point3d.Origin), direction = Direction.IfNone(Vector3d.ZAxis),
        };
        Span<rhino_color> bands = effect.bands;
        colors[..int.Min(colors.Length, bands.Length)].CopyTo(bands);
        return effect;
    }

    internal ViewportContours Implied() => this with { Enabled = Enabled || Conversions.Present(this != new ViewportContours(), value: true) };
}

public sealed record ViewportParallelLines {
    public Option<bool> Enabled { get; init; }
    [Range(1, 8)] public Option<byte> Pixels { get; init; }
    [Range(1, 20)] public Option<byte> Separation { get; init; }
    [Range(-180, 180), Unit(AngleUnit.Degree)] public Option<int> RotationDegrees { get; init; }

    internal ViewportParallelLines Implied() => this with { Enabled = Enabled || Conversions.Present(this != new ViewportParallelLines(), value: true) };
}
