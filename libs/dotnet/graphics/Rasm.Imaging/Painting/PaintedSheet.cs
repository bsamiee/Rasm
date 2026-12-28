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
    [Description("What dots are drawn out along and move with, in place of what the picture shows by itself")]
    public Option<FormGuides> Form { get; init; }

    public EffectNeeds Needs => Form.Map(static guides => guides.Needs).IfNone(EffectNeeds.None);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        ColorEncoding light = new(context.Working, new Transfer.Linear());
        Picture seen = input.Converted(context.Encoding, light);
        return Form.Traverse(guides => guides.Led(seen, light, (float)Uniformity.Pixels(context.Canvas), context)).As().Map(lead => Some<EffectResult>(
            new Picture.Filtered(seen, new ImageFilter.Stippled(this, context.Working) { Lead = lead.IfNone(static () => new FormLead()) }).Converted(light, context.Encoding)));
    }
}

[Description("A picture painted on a sheet, in washes that run and dry and in marks of a loaded brush")]
public sealed record PaintedSheet : IEffect<PaintedSheet> {
    // --- [PAINTINGS]

    public static PaintedSheet Default { get; } = new();
    public static PaintedSheet WetInWet { get; } = Default with { Media = [PaintMedium.WetInWet], Steps = [PaintStep.LeftWet, PaintStep.Dropped] };
    public static PaintedSheet Oil { get; } = Default with {
        Media = [PaintMedium.Oil],
        Sheet = PaintSheet.Canvas,
        Steps = [PaintStep.BlockedIn, PaintStep.WorkedUp, PaintStep.Detailed],
        Light = new SheetLight { TowardRight = -0.7f, TowardDown = -0.5f, TowardNear = 0.5f, Ambient = 0.5f, Spread = Angle.FromDegrees(5d) },
    };
    public static PaintedSheet FourEarths { get; } = Oil with { Media = [PaintMedium.FourEarths] };
    public static PaintedSheet OilOverWatercolor { get; } = Oil with {
        Media = [PaintMedium.Watercolor, PaintMedium.Oil],
        Sheet = PaintSheet.Rough,
        Steps = [PaintStep.Washed, PaintStep.WorkedUp with { Medium = 2 }, PaintStep.Detailed],
    };
    [Description("A wash of watercolor under dry brush, touched in with gouache and finished in oil")]
    public static PaintedSheet MixedMedia { get; } = Oil with {
        Media = [PaintMedium.Watercolor, PaintMedium.Gouache, PaintMedium.Oil],
        Sheet = PaintSheet.ColdPressed,
        Steps = [PaintStep.Washed, PaintStep.Scumbled, PaintStep.TouchedIn with { Medium = 2 }, PaintStep.WorkedUp with { Medium = 3 }],
    };
    public static PaintedSheet DryBrush { get; } = Default with { Sheet = PaintSheet.Rough, Steps = [PaintStep.Washed, PaintStep.Scumbled] };

    // --- [SETTINGS]

    [Description("Width of the painting, which every other length is measured against")]
    [Range(0.001d, 100d)][Usual(0.1d, 1d)] public UnitsNet.Length Width { get; init; } = UnitsNet.Length.FromCentimeters(30d);

    public PaintSheet Sheet { get; init; } = PaintSheet.ColdPressed;

    [Description("Paints it is made with, the first one for steps that name none")]
    public Seq<PaintMedium> Media { get; init; } = [PaintMedium.Watercolor];

    [Description("Washes and marks, each laid over what the last one left")]
    public Seq<PaintStep> Steps { get; init; } = [PaintStep.Washed];

    [Description("Lamp over the finished sheet, all ambient for its color alone")]
    public SheetLight Light { get; init; } = new() { TowardNear = 1f, Ambient = 1f };

    [Description("What strokes turn along, stop at and move with, in place of what the picture shows by itself")]
    public Option<FormGuides> Form { get; init; }

    // --- [PAINTING]

    public EffectNeeds Needs => Form.Map(static guides => guides.Needs).IfNone(EffectNeeds.None);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        Picture seen = input.Converted(context.Encoding, ColorEncoding.LinearSrgb);
        float finest = context.Canvas.Width * (float)(Steps.Fold(Width, static (least, step) => UnitMath.Min(least, step.Brush.Width)) / Width);
        return Form.Traverse(guides => guides.Led(seen, ColorEncoding.LinearSrgb, 0.25f * finest, context)).As().Map(lead => Some<EffectResult>(
            new Picture.Filtered(seen, new ImageFilter.Painted(this) { Lead = lead.IfNone(static () => new FormLead()) }).Converted(ColorEncoding.LinearSrgb, context.Encoding)));
    }
}
