using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.UI.Editing.Properties;

namespace Rasm.Imaging.Effects.Grading;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ColorLut(Option<string> Lut, LutInput Input) : IEffect<ColorLut>, IDomains<ColorLut> {
    public static ColorLut Default { get; } = new(None, LutInput.Encoded.Default);

    public static Seq<DomainRule<ColorLut>> Domains { get; } =
        [DomainRule.Of(
            (ColorLut state) => state.Lut,
            static _ => new FileRules(FileChoice.Open) { Kinds = [("Color table", toSeq(LutFormat.Items).Map(static format => format.Extension))] })];

    public EffectNeeds Needs => new() { Luts = Lut.ToSeq() };

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => Lut.Traverse(path => (context.Lut(path), Input.Space).Apply(PixelPass (table, space) => new PixelPass.Point(input, space.Around(context.Encoding, table))).As()).As();
}

public closed record LutInput {
    public Fin<LutSpace> Space
        => this switch {
            Encoded { Gamut: var gamut, Transfer: var transfer } => LutSpace.Of(new ColorEncoding(gamut, transfer)),
            Log { Grading: var grading } => grading.Space,
        };

    public sealed record Encoded(Gamut Gamut, Transfer Transfer) : LutInput, IDomains<Encoded> {
        public static Encoded Default { get; } = new(Gamut.StandardRgb, Transfer.Gamma.Srgb);

        public static Seq<DomainRule<Encoded>> Domains { get; } = [DomainRule.Of((Encoded state) => state.Gamut, static _ => Gamut.Known)];
    }

    public sealed record Log(GradingLog Grading) : LutInput {
        public static Log Default { get; } = new(GradingLog.AgXLog);
    }
}

[SmartEnum<string>]
public sealed partial class GradingLog {
    public static readonly GradingLog AgXLog = new("agx-log", AgXBase.Log);
    public static readonly GradingLog FilmicLog = new("filmic-log", LutSpace.Filmic);

    public Fin<LutSpace> Space { get; }
}
