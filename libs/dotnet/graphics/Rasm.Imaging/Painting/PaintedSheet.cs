using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using UnitsNet;

namespace Rasm.Imaging.Painting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed partial record Kuwahara : IEffect<Kuwahara> {
    [Description("Where the brush is as wide as stated. Elsewhere it takes the least share of that")]
    public Option<Coverage> Widest { get; init; }

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from radii in Widest.Traverse(coverage => coverage.Plane(input, context)).As()
           select Radius.Pixels(context.Canvas) < 0.5d
               ? Option<EffectResult>.None
               : Some<EffectResult>(new Picture.Filtered(input, new ImageFilter.Flattened(this) { Radii = radii.Flatten() }));
}

public sealed partial record Stipple : IEffect<Stipple> {
    [Description("Whether dots move on from where they stood in the frame before, in place of being set anew in every frame")]
    public bool Following { get; init; }

    public EffectNeeds Needs => new() { Time = Following };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        ColorEncoding light = new(context.Working, new Transfer.Linear());
        return Some<EffectResult>(new Picture.Filtered(input.Converted(context.Encoding, light), new ImageFilter.Stippled(this, context.Working)).Converted(light, context.Encoding));
    }
}

[Description("A picture painted on a sheet, in washes that run and dry and in marks of a loaded brush")]
public sealed record PaintedSheet : IEffect<PaintedSheet> {
    // --- [PAINTINGS]

    public static PaintedSheet Default { get; } = new();
    public static PaintedSheet WetInWet { get; } = Default with { Water = PaintWater.WetInWet, Steps = [PaintStep.LeftWet, PaintStep.Dropped] };
    public static PaintedSheet Oil { get; } = Default with {
        Palette = PaintPalette.Oil,
        Sheet = PaintSheet.Canvas,
        Water = PaintWater.Oil,
        Steps = [PaintStep.BlockedIn, PaintStep.WorkedUp, PaintStep.Detailed],
        Light = new SheetLight { TowardRight = -0.7f, TowardDown = -0.5f, TowardNear = 0.5f, Ambient = 0.5f, Spread = Angle.FromDegrees(5d) },
    };
    public static PaintedSheet FourEarths { get; } = Oil with { Palette = PaintPalette.FourEarths };
    public static PaintedSheet DryBrush { get; } = Default with { Sheet = PaintSheet.Rough, Steps = [PaintStep.Washed, PaintStep.Scumbled] };

    // --- [SETTINGS]

    [Description("Width of the painting, which every other length is measured against")]
    [Range(0.001d, 100d)][Usual(0.1d, 1d)] public UnitsNet.Length Width { get; init; } = UnitsNet.Length.FromCentimeters(30d);

    public PaintPalette Palette { get; init; } = PaintPalette.Watercolor;
    public PaintSheet Sheet { get; init; } = PaintSheet.ColdPressed;

    [Description("How the water of a wash runs and dries, or how stiff a paint is")]
    public PaintWater Water { get; init; } = PaintWater.Watercolor;

    [Description("Washes and marks, each laid over what the last one left")]
    public Seq<PaintStep> Steps { get; init; } = [PaintStep.Washed];

    [Description("Lamp over the finished sheet, all ambient for its color alone")]
    public SheetLight Light { get; init; } = new() { TowardNear = 1f, Ambient = 1f };

    // --- [PAINTING]

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Fault.Unless(Width > UnitsNet.Length.Zero && !Steps.IsEmpty, ImagingReason.Range, (Width, Steps.Count)).Map(_ => Some<EffectResult>(
            new Picture.Filtered(input.Converted(context.Encoding, ColorEncoding.LinearSrgb), new ImageFilter.Painted(this)).Converted(ColorEncoding.LinearSrgb, context.Encoding)));
}
