using System.Text.Json.Serialization;
using Darkroom.Chain;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record OutputDither(Dither Method, float Amount) : IPixelStage<OutputDither> {
    public static OutputDither Default { get; } = new(Dither.WhiteNoise, 1f);

    public static Fin<Option<PixelPass>> Pass(OutputDither state, PixelPass input, PassContext context) =>
        context.Depth.Bind(static depth => depth.Levels).Map(PixelPass (levels) => new PixelPass.Quantized(input, state.Method.Quantized(levels, state.Amount)));
}

[SmartEnum<string>]
internal sealed partial class GradingLog {
    public static readonly GradingLog AgXLog = new("agx-log", FormationTables.AgXLog);
    public static readonly GradingLog FilmicLog = new("filmic-log", LutSpace.Filmic);

    public LutSpace Space { get; }
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
[JsonPolymorphic]
[JsonDerivedType(typeof(Encoded), nameof(Encoded))]
[JsonDerivedType(typeof(Log), nameof(Log))]
internal abstract partial record LutInput {
    public abstract LutSpace Space { get; }

    public sealed record Encoded(Gamut Gamut, Transfer Transfer) : LutInput {
        public static Encoded Default { get; } = new(Gamut.StandardRgb, Transfer.Gamma.Srgb);

        public override LutSpace Space => LutSpace.Of(new ColorEncoding(Gamut, Transfer));
    }

    public sealed record Log(GradingLog Grading) : LutInput {
        public static Log Default { get; } = new(GradingLog.AgXLog);

        public override LutSpace Space => Grading.Space;
    }
}

internal sealed record LutLook(Option<string> Lut, LutInput Input) : IPixelStage<LutLook> {
    private static readonly Func<(string Path, DateTime Written), Fin<ColorTransform>> Tables =
        memoUnsafe(static ((string Path, DateTime Written) source) => LutFormat.Read(source.Path).RunSafe());

    public static LutLook Default { get; } = new(None, LutInput.Encoded.Default);

    public static Fin<Option<PixelPass>> Pass(LutLook state, PixelPass input, PassContext context) =>
        state.Lut.Traverse(path =>
            from written in Try.lift(() => File.GetLastWriteTimeUtc(path)).Run()
            from table in Tables((path, written))
            select (PixelPass)new PixelPass.Point(input, state.Input.Space.Around(new ColorEncoding(context.Working, context.Signal), table))).As();
}
