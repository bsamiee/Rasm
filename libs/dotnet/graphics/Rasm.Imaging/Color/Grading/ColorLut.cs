using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ColorLut(Option<string> Lut, LutInput Input) : IEffect<ColorLut>, IDomains<ColorLut> {
    public static ColorLut Default { get; } = new(None, LutInput.Encoded.Default);

    public static Seq<DomainRule<ColorLut>> Domains { get; } =
        [DomainRule.Of(
            (ColorLut state) => state.Lut,
            static _ => new FileRules(FileChoice.Open) { Kinds = [("Color table", toSeq(LutFormat.Items).Map(static format => format.Extension))] })];

    [Description("Share of the picture's own light and dark kept under the look")]
    [Range(0f, 1f)] public float KeptTone { get; init; }
    [Description("Share of the picture's own color kept under the look")]
    [Range(0f, 1f)] public float KeptColor { get; init; }
    [Description("Carry light on past both ends of the table, brighter and darker")]
    public bool Extended { get; init; }

    public EffectNeeds Needs => new() { Luts = Lut.ToSeq() };

    private ColorTransform Kept(ColorTransform table) => ColorTransform.Of(table.Steps.Map(step => step is ColorTransform.Cube cube
        ? cube with { KeptTone = KeptTone, KeptColor = KeptColor, Extended = Extended } : step));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Lut.Traverse(path => (context.Lut(path), Input.Space).Apply(EffectResult (table, space) => new Picture.Transformed(input, space.Around(context.Encoding, Kept(table)))).As()).As();
}

public closed record LutInput {
    public sealed record Encoded(Gamut Gamut, Transfer Transfer) : LutInput, IDomains<Encoded> {
        public static Encoded Default { get; } = new(Gamut.StandardRgb, Transfer.Gamma.Srgb);

        public static Seq<DomainRule<Encoded>> Domains { get; } = [
            DomainRule.Of(static (Encoded state) => state.Gamut, static _ => Gamut.Known),
            DomainRule.Of(static (Encoded state) => state.Transfer, static _ => Transfer.Known),
        ];
    }

    public sealed record Log(GradingLog Grading) : LutInput {
        public static Log Default { get; } = new(GradingLog.AgXLog);
    }

    public Fin<LutSpace> Space
        => this switch {
            Encoded { Gamut: var gamut, Transfer: var transfer } => LutSpace.Of(new ColorEncoding(gamut, transfer)),
            Log { Grading: var grading } => grading.Space,
        };
}

[SmartEnum<string>]
public sealed partial class GradingLog {
    public static readonly GradingLog AgXAllocation = new("agx-allocation", LutSpace.AgXLog);
    public static readonly GradingLog AgXLog = new("agx-log", ViewTransform.AgXLog());
    public static readonly GradingLog FilmicLog = new("filmic-log", LutSpace.Filmic);

    public Fin<LutSpace> Space { get; }
}
