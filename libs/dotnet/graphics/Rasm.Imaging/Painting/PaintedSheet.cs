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
               : Some<EffectResult>(new Picture.Filtered(input, new KuwaharaFilter(this) { Radii = radii.Flatten() }));
}

[Description("Calm patches along the form of the picture, as a broad dry brush leaves them")]
public sealed record KuwaharaFilter(Kuwahara Brush) : ImageFilter {
    [Description("Where the brush is as wide as stated, in red. Elsewhere it takes its least share")] public Option<Picture> Radii { get; init; }
    [Description("Region of each pixel as a whole number. A brush reads its own alone")] public Option<Picture> Regions { get; init; }
    [Description("Directions the brush lies along. Those of the picture itself without them")] public Option<Picture> Form { get; init; }
}

public sealed partial record Stipple : IEffect<Stipple>, IDomains<Stipple> {
    public static Seq<DomainRule<Stipple>> Domains { get; } = [DomainRule.Of(static (Stipple state) => state.Stamp, static _ => EffectFiles.Picture)];

    [Description("Shape of a mark in red, drawn toward the right. It stretches along the form as a dot does")]
    public Option<string> Stamp { get; init; }

    [Description("What dots are drawn out along and move with, in place of what the picture shows by itself")]
    public Option<FormGuides> Form { get; init; }

    public EffectNeeds Needs => Form.Map(static guides => guides.Needs).IfNone(EffectNeeds.None) + new EffectNeeds { Images = Stamp.ToSeq() };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        ColorEncoding light = ColorEncoding.Linear(context.Working);
        Picture seen = input.Converted(context.Encoding, light);
        return from stamp in Stamp.Traverse(context.Image).As()
               from lead in Form.Traverse(guides => guides.Led(seen, light, (float)Uniformity.Pixels(context.Canvas), context)).As()
               let marks = new StippleFilter(this, context.Working) { Lead = lead.IfNone(static () => new FormLead()), Stamp = stamp.Map(static frame => Picture.Of(frame)) }
               select Some<EffectResult>(new Picture.Filtered(seen, marks).Converted(light, context.Encoding));
    }
}

public sealed record StippleFilter(Stipple Dots, Gamut Working) : ImageFilter {
    [Description("What dots are drawn out along and move with")] public FormLead Lead { get; init; } = new();
    [Description("Shape of a dot in red over its square, drawn to the right, in place of a disc")] public Option<Picture> Stamp { get; init; }
    [Description("Places to begin from, as this filter gives them")] public Option<Picture> Start { get; init; }
    [Description("Gives a texel for each dot in place of the drawing: its place in pixels right and down, below 0 where there is none, and the pixels of full darkness it stands for")]
    public bool Places { get; init; }
}

public sealed record SprayMask(Coverage Aim) {
    [Description("Where drops may land after spreading past the aim")]
    public Coverage Stencil { get; init; } = Coverage.Whole;

    internal Fin<(Option<Picture> Deposit, Option<Picture> Contact)> Drawn(Picture input, EffectContext context)
        => from aim in Aim.Plane(input, context)
           from stencil in Stencil.Plane(input, context)
           let deposit = aim.Map(Picture (place) => new Picture.Positional(place, new PositionalOperation.Channels(place,
               ChannelSource.InputRed, ChannelSource.InputGreen, ChannelSource.InputBlue, ChannelSource.InputRed)))
           select (deposit.IsNone && stencil.IsNone ? Some(input.Opaque) : deposit, stencil);
}

[Description("A picture painted on a sheet in washes, brush strokes and sprays of pigment")]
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
    [Description("Shell gold flicked over dry gouache on smooth paper")]
    public static PaintedSheet Illumination { get; } = Default with {
        Media = [PaintMedium.Gouache, PaintMedium.Illumination],
        Sheet = PaintSheet.HotPressed,
        Steps = [PaintStep.Washed, PaintStep.Spattered with { Medium = 2, Spray = PaintSpray.Flicked with { Mix = [1f] } }],
        Light = new SheetLight { TowardRight = -0.35f, TowardDown = -0.2f, TowardNear = 1f, Ambient = 0.5f, Spread = Angle.FromRadians(0.08d) },
    };
    public static PaintedSheet DryBrush { get; } = Default with { Sheet = PaintSheet.Rough, Steps = [PaintStep.Washed, PaintStep.Scumbled] };
    public static PaintedSheet Sprayed { get; } = Default with {
        Media = [PaintMedium.HangingEnamel],
        Steps = [PaintStep.Washed, PaintStep.Sprayed with { Drawing = 1, Spray = PaintSpray.Can with { Mix = [1f] }, Seconds = PaintStep.LeftWet.Seconds }],
        Sprays = [new SprayMask(Coverage.Center)],
    };
    public static PaintedSheet Spattered { get; } = Default with {
        Steps = [PaintStep.Washed, PaintStep.Spattered with { Spray = PaintSpray.Flicked with { Mix = [1f] } }],
    };

    // --- [SETTINGS]

    [Description("Width of the painting, which every other length is measured against")]
    [Range(0.001d, 100d)][Usual(0.1d, 1d)] public UnitsNet.Length Width { get; init; } = UnitsNet.Length.FromCentimeters(30d);

    public PaintSheet Sheet { get; init; } = PaintSheet.ColdPressed;

    [Description("Paints it is made with, the first one for steps that name none")]
    public Seq<PaintMedium> Media { get; init; } = [PaintMedium.Watercolor];

    [Description("Washes, marks, sprays and rubbings, each laid over what the last one left")]
    public Seq<PaintStep> Steps { get; init; } = [PaintStep.Washed];

    [Description("Aim and stencil for each drawing named by a spray step, counted from one")]
    public Seq<SprayMask> Sprays { get; init; }

    [Description("Lamp over the finished sheet, all ambient for its color alone")]
    public SheetLight Light { get; init; } = new() { TowardNear = 1f, Ambient = 1f };

    [Description("What strokes turn along, stop at and move with, in place of what the picture shows by itself")]
    public Option<FormGuides> Form { get; init; }

    // --- [PAINTING]

    private Seq<Option<SprayMask>> Drawings => Sprays.Take(Steps.Fold(0, static (last, step) => int.Max(last, step.Drawing)))
        .Map((spray, index) => Steps.Exists(step => step.Drawing == index + 1) ? Some(spray) : None);

    public EffectNeeds Needs => Drawings.Somes().Fold(Form.Map(static guides => guides.Needs).IfNone(EffectNeeds.None),
        static (needs, spray) => needs + spray.Aim.Needs + spray.Stencil.Needs);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        Picture seen = input.Converted(context.Encoding, ColorEncoding.LinearSrgb);
        float finest = context.Canvas.Width * (float)(Steps.Fold(Width, static (least, step) => UnitMath.Min(least, step.Brush.Width)) / Width);
        return from strokes in Drawings.Traverse(slot => slot.Traverse(spray => spray.Drawn(input, context)).As()
                   .Map(static drawn => drawn.IfNone((Option<Picture>.None, Option<Picture>.None)))).As()
               from lead in Form.Traverse(guides => guides.Led(seen, ColorEncoding.LinearSrgb, 0.25f * finest, context)).As()
               let paint = new PaintFilter(this) { Lead = lead.IfNone(static () => new FormLead()), Strokes = strokes }
               select Some<EffectResult>(new Picture.Filtered(seen, paint).Converted(ColorEncoding.LinearSrgb, context.Encoding));
    }
}

[Description("Paint on a sheet. The picture and the painting are linear light of Rec.709")]
public sealed record PaintFilter(PaintedSheet Work) : ImageFilter {
    [Description("Height of the bare sheet in meters, in place of its tooth")] public Option<Picture> Relief { get; init; }
    [Description("Region of each pixel as a whole number. Paint stays inside its region")] public Option<Picture> Regions { get; init; }
    [Description("What strokes turn along, stop at and move with")] public FormLead Lead { get; init; } = new();
    [Description("Air over the wet sheet, in meters per second to the right and down")] public Option<Picture> Air { get; init; }
    [Description("Pigment, water, load and coverage, then brush contact. A rubbing reads coverage in alpha and the position across, pressure and heading in contact. A spray takes its aim from the first picture’s alpha and the openings of its stencil from the second’s red")]
    public Seq<(Option<Picture> Deposit, Option<Picture> Contact)> Strokes { get; init; }
    [Description("A map for lighting the paint elsewhere, in place of the lit painting")] public Option<PaintMap> Surface { get; init; }
}
