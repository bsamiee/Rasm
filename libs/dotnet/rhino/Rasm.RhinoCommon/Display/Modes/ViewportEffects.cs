using System.ComponentModel.DataAnnotations;
using System.Drawing;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ViewportEffects {
    public Option<Color> FadeColor { get; init => field = value.Unnamed(); }
    [Range(0d, 1d)] public Option<float> Fade { get; init; }
    [Range(0d, 1d)] public Option<float> Dither { get; init; }
    public Option<float> HatchStrength { get; init; }
    public Option<float> HatchPixels { get; init; }

    internal NativeAppearance Runtime
        => (FadeColor.IsSome || Fade.IsSome ? NativeAppearance.Fade : NativeAppearance.None)
            | (Dither.IsSome ? NativeAppearance.Dither : NativeAppearance.None)
            | (HatchStrength.IsSome || HatchPixels.IsSome ? NativeAppearance.Hatch : NativeAppearance.None);

    internal static ViewportEffects Read(DisplayPipelineAttributes attributes) {
        attributes.GetColorFadeEffect(out Color color, out float fade);
        attributes.GetDiagonalHatchEffect(out float strength, out float width);
        return new() { FadeColor = color, Fade = fade, Dither = attributes.GetDitherTransparencyEffect(), HatchStrength = strength, HatchPixels = width };
    }

    internal void Apply(DisplayPipelineAttributes attributes) {
        ViewportEffects held = Read(attributes);
        (from color in FadeColor || held.FadeColor
         from amount in Fade || held.Fade
         where Runtime.HasFlag(NativeAppearance.Fade)
         select (Color: color, Amount: amount)).Iter(fade => attributes.SetColorFadeEffect(in fade.Color, in fade.Amount));
        Dither.Iter(amount => attributes.SetDitherTransparencyEffect(in amount));
        (from strength in HatchStrength || held.HatchStrength
         from width in HatchPixels || held.HatchPixels
         where Runtime.HasFlag(NativeAppearance.Hatch)
         select (Strength: strength, Width: width)).Iter(hatch => attributes.SetDiagonalHatchEffect(in hatch.Strength, in hatch.Width));
    }
}

public enum ViewportDynamicRange {
    Standard = rhino_mode_dynamic_range.standard,
    Float16 = rhino_mode_dynamic_range.float16,
    Float32 = rhino_mode_dynamic_range.float32,
}

public sealed record ViewportRendering {
    public Option<ViewportDynamicRange> DynamicRange { get; init; }
    public Option<double> SsaoRadiusMultiplier { get; init; }
    public Option<bool> CustomRenderMeshes { get; init; }
    public Option<bool> PostGamma { get; init; }
    public Option<bool> SurfaceColor { get; init; }

    internal NativeAppearance Runtime => this == new ViewportRendering() ? NativeAppearance.None : NativeAppearance.Rendering;

    internal static ViewportRendering Read(rhino_mode_rendering held)
        => new() {
            DynamicRange = (ViewportDynamicRange)held.dynamic_range, SsaoRadiusMultiplier = held.ssao_radius_multiplier, CustomRenderMeshes = held.custom_render_meshes,
            PostGamma = held.post_gamma, SurfaceColor = held.surface_color,
        };

    internal Seq<Step<DisplayModeDescription>> Steps()
        => Runtime is NativeAppearance.None ? [] : [Step.Write<DisplayModeDescription>(draft => IO.lift(() =>
            DisplayModes.ReadRendering(draft).Bind(held => DisplayModes.WriteRendering(draft, held with {
                dynamic_range = DynamicRange.Map(static value => (rhino_mode_dynamic_range)value).IfNone(held.dynamic_range),
                ssao_radius_multiplier = SsaoRadiusMultiplier.IfNone(held.ssao_radius_multiplier),
                custom_render_meshes = CustomRenderMeshes.IfNone(held.custom_render_meshes),
                post_gamma = PostGamma.IfNone(held.post_gamma),
                surface_color = SurfaceColor.IfNone(held.surface_color),
            }))))];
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
    public Option<double> RotationRadians { get; init; }
    public Option<Point3d> Point { get; init; }
    public Option<Vector3d> Direction { get; init; }

    internal NativeAppearance Runtime => this == new ViewportContours() ? NativeAppearance.None : NativeAppearance.Iso;

    internal static ViewportContours Read(Option<ModeIsoProfile> effect)
        => effect.Map(static held => new ViewportContours {
            Enabled = true, Mode = held.Mode, Frequency = held.Frequency, Bands = held.Bands.Take(held.Count).Strict(), GapColor = held.GapColor, GapSize = held.GapSize,
            DiscardGap = held.DiscardGap, Falloff = held.Falloff, RotationRadians = held.RotationRadians, Point = held.Point, Direction = held.Direction,
        }).IfNone(static () => new ViewportContours { Enabled = false });

    internal ViewportContours Implied() => this with { Enabled = Enabled || Conversions.Present(this != new ViewportContours(), value: true) };

    internal Seq<Step<DisplayModeDescription>> Steps()
        => Enabled.Map(shown => Step.Write<DisplayModeDescription>(draft => IO.lift(() => DisplayModes.ReadIso(draft)
            .Map(held => Conversions.Present(shown, Over(held.IfNone(static () => ModeIsoProfile.From(new IsoDrawEffect())))))
            .Bind(effect => DisplayModes.WriteIso(draft, effect))))).ToSeq();

    private ModeIsoProfile Over(ModeIsoProfile held)
        => held with {
            Mode = Mode.IfNone(held.Mode),
            Frequency = Frequency.IfNone(held.Frequency),
            Count = Bands.Map(static colors => colors.Count).IfNone(held.Count),
            Bands = Bands.Map(colors => (colors + held.Bands.Skip(colors.Count)).Take(held.Bands.Count).Strict()).IfNone(held.Bands),
            GapColor = GapColor.IfNone(held.GapColor),
            GapSize = GapSize.IfNone(held.GapSize),
            Falloff = Falloff.IfNone(held.Falloff),
            RotationRadians = RotationRadians.IfNone(held.RotationRadians),
            DiscardGap = DiscardGap.IfNone(held.DiscardGap),
            Point = Point.IfNone(held.Point),
            Direction = Direction.IfNone(held.Direction),
        };
}

public sealed record ViewportParallelLines {
    private const int Effect = 1;

    private static readonly Option<string> s_section = "Shading";
    private static readonly ModeKey s_enabled = new(s_section, "ShadingEffect");
    private static readonly ModeKey s_width = new(s_section, "ParallelLineWidth");
    private static readonly ModeKey s_separation = new(s_section, "ParallelLineSeparation");
    private static readonly ModeKey s_rotation = new(s_section, "ParallelLineRotation");

    public Option<bool> Enabled { get; init; }
    [Range(1, 8)] public Option<byte> Pixels { get; init; }
    [Range(1, 20)] public Option<byte> Separation { get; init; }
    [Range(-180, 180)] public Option<int> RotationDegrees { get; init; }

    internal static ViewportParallelLines Read(ModeTable rows)
        => new() {
            Enabled = rows.Rows.Find(s_enabled).Bind(ModeValue.Number<int>).Map(static effect => effect is Effect), Pixels = rows.Rows.Find(s_width).Bind(ModeValue.Number<byte>),
            Separation = rows.Rows.Find(s_separation).Bind(ModeValue.Number<byte>), RotationDegrees = rows.Rows.Find(s_rotation).Bind(ModeValue.Number<int>),
        };

    internal ViewportParallelLines Implied() => this with { Enabled = Enabled || Conversions.Present(this != new ViewportParallelLines(), value: true) };

    internal HashMap<ModeKey, ModeValue> Rows()
        => toHashMap(Seq(
            Enabled.Map(static on => (s_enabled, on ? Effect : 0)), Pixels.Map(static value => (s_width, (int)value)),
            Separation.Map(static value => (s_separation, (int)value)), RotationDegrees.Map(static value => (s_rotation, value)))
            .Somes().Map(static row => (row.Item1, (ModeValue)new ModeValue.Whole(row.Item2))));
}
