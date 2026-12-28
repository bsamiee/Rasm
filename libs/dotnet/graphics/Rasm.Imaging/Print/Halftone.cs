using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;
using static Rasm.Imaging.Media.MediaTypes;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Screening(PrintProcess Process, float TexelSize, Vector2 Corner, int Rounds) : PositionalOperation;

public sealed record Halftone(
    [property: Description("Plates in print order with their inks, screens and press units, and the paper")] PrintProcess Process,
    [property: Description("Distance between neighboring dots of the first plate")] ShortSideLength Size) : IEffect<Halftone>, IDomains<Halftone> {
    public static Seq<DomainRule<Halftone>> Domains { get; } = [
        DomainRule.Of(static (Halftone state) => state.Size, static _ => Scale.Free with { Usual = Some((0.005d, 0.08d)) }),
    ];

    public static Halftone Default { get; } = new(PrintProcess.BlackNewsprint, ShortSideLength.Create(PixelExtent.Reference.Share(8d)));
    public static Halftone Newsprint { get; } = Default with { Process = PrintProcess.Newsprint };
    public static Halftone Offset { get; } = Default with { Process = PrintProcess.Offset };
    public static Halftone Risograph { get; } = Default with {
        Process = PrintProcess.Risograph.EachPlate(static plate => plate with {
            screen = plate.screen with { ruling = 75f, lattice = screen_lattice_square, mark = screen_mark_round, grain = default },
        }),
    };
    public static Halftone ScreenPrint { get; } = Default with { Process = PrintProcess.ScreenPrint };

    [Description("Mark every plate prints in place of its own")]
    public Option<Screen_mark> Mark { get; init; }

    [Description("Times the grains of a screen push each other apart")]
    [Range(1, 32)] public int Rounds { get; init; } = 6;

    public static Halftone Lines { get; } = Default with { Mark = Some(screen_mark_line) };
    public static Halftone CrossedLines { get; } = Default with { Mark = Some(screen_mark_crossed_lines) };
    public static Halftone Stars { get; } = Default with { Mark = Some(screen_mark_star) };

    [Description("Colors on white that take the place of the plates' own inks, first plate first")]
    public Seq<Unicolour> Inks { get; init; }

    [Description("Color of the sheet in place of the stock's own")]
    public Option<Unicolour> Paper { get; init; }

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        PixelExtent canvas = context.Canvas;
        Vector2 origin = context.Window.Map(static region => new Vector2(region.Origin.X, region.Origin.Y)).IfNone(Vector2.Zero);
        ColorEncoding light = ColorMetadata.LinearSrgb.Encoding;
        float ruling = Process.Plates.Head.Map(static plate => plate.Settings.screen.ruling).IfNone(0f);
        float texel = (float)(UnitsNet.Length.FromInches(1m).Meters.ToDouble() / (ruling * Size.Pixels(canvas)));
        PrintProcess inked = Mark.Fold(Process, static (held, mark) => held.EachPlate(plate => plate with { screen = plate.screen with { mark = mark } })).Colored(Inks);
        return from plates in Process.Valid
               from valid in Fault.Unless(float.IsNormal(texel) && texel > 0f && Rounds is >= 1 and <= 32, ImagingReason.Range, (Size, ruling, Rounds))
               let corner = (origin - new Vector2(canvas.Width, canvas.Height) / 2f) * texel
               select Some<EffectResult>(new Picture.Positional(input.Converted(context.Encoding, light),
                   new Screening(Paper.Fold(inked, static (held, paper) => held.On(paper)), texel, corner, Rounds)).Converted(light, context.Encoding));
    }
}
