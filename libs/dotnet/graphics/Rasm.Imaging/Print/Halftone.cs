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

public sealed record Screening(Print_process Process, Vector2 Corner, int Rounds) : PositionalOperation;

public sealed record Halftone(
    [property: Description("Inks, plates, press and stock")] Print_process Process,
    [property: Description("Distance between neighboring dots of the first plate")] ShortSideLength Size) : IEffect<Halftone>, IDomains<Halftone> {
    public static Seq<DomainRule<Halftone>> Domains { get; } = [
        DomainRule.Of(static (Halftone state) => state.Size, static _ => Scale.Free with { Usual = Some((0.005d, 0.08d)) }),
    ];

    public static Halftone Default { get; } = new(print_process_newsprint with { count = 1u }, ShortSideLength.Create(PixelExtent.Reference.Share(8d)));
    public static Halftone Newsprint { get; } = Default with { Process = print_process_newsprint };
    public static Halftone Offset { get; } = Default with { Process = print_process_offset };
    public static Halftone Risograph { get; } = Default with { Process = print_process_risograph.Screened(static screen => screen with { ruling = 75f, lattice = screen_lattice_square, mark = screen_mark_round, grain = default }) };
    public static Halftone ScreenPrint { get; } = Default with { Process = print_process_screen_print };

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

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        PixelExtent canvas = context.Window.Map(static region => region.Extent).IfNone(context.Extent);
        Vector2 origin = context.Window.Map(static region => new Vector2(region.Origin.X, region.Origin.Y)).IfNone(Vector2.Zero);
        ColorEncoding light = ColorMetadata.LinearSrgb.Encoding;
        float ruling = Process.plates[0].screen.ruling;
        float texel = (float)(UnitsNet.Length.FromInches(1m).Meters.ToDouble() / (ruling * Size.Pixels(canvas)));
        Print_process inked = Mark.Fold(Process, static (held, mark) => held.Screened(screen => screen with { mark = mark })).Inked(Inks.Map(ink => light.Gamut.Linear(ink).AsVector3())) with { texel_size = texel };
        return from valid in Fault.Unless(float.IsNormal(texel) && texel > 0f && Process.count is >= 1u and <= (uint)Print_limit.plates && Rounds is >= 1 and <= 32, ImagingReason.Range, (Size, ruling, Process.count, Rounds))
               let process = Paper.Map(paper => light.Gamut.Linear(paper).AsVector3()).Fold(inked, static (held, paper) => held.On(paper))
               let corner = (origin - new Vector2(canvas.Width, canvas.Height) / 2f) * texel
               select Some<EffectResult>(new PixelPass.Positional(input.Converted(context.Encoding, light), new Screening(process, corner, Rounds)).Converted(light, context.Encoding));
    }
}
