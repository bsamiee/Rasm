using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ReadoutRun {
    public sealed record Text(string Content) : ReadoutRun;

    public sealed record Value(Scalar Of, ReadoutFormat Format) : ReadoutRun;

    public sealed record Displacement : ReadoutRun;
}

public sealed record Readout(params Seq<ReadoutRun> Runs) {
    public static Readout Of(ReadoutText text) => new(text.Runs);

    public static implicit operator Readout(string text) => new(new ReadoutRun.Text(text));

    public static implicit operator Readout(Bound value) => Of($"{value}");
}

[InterpolatedStringHandler]
public ref struct ReadoutText {
    private static readonly ReadoutFormat s_plain = Scale.Free.Dimension;
    private static readonly ReadoutRun s_comma = new ReadoutRun.Text(", ");

    public ReadoutText(int _, int __) : this() { }

    internal Seq<ReadoutRun> Runs { readonly get; private set; }

    public void AppendLiteral(string text) => Runs = Runs.Add(new ReadoutRun.Text(text));

    [OverloadResolutionPriority(1)]
    public void AppendFormatted(Bound value)
        => Runs += BoundComponents.For(value)
            .Map(codec => codec.Formats(value).Map((format, index) => (ReadoutRun)new ReadoutRun.Value(value.Number(index), format)).Intersperse(s_comma))
            .IfFail(_ => value.Text.Map<ReadoutRun>(static text => new ReadoutRun.Text(text)).ToSeq());

    public void AppendFormatted(Scalar value) => Runs = Runs.Add(new ReadoutRun.Value(value, FormatOf(value).IfNone(s_plain)));

    private static Option<ReadoutFormat> FormatOf(Scalar scalar)
        => scalar switch {
            Scalar.Read { Of: var bound, Component: var component } => BoundComponents.For(bound).ToOption().Bind(codec => codec.Formats(bound).At(component)),
            Scalar.Applied { Left: var left, Right: var right } => FormatOf(left) || FormatOf(right),
            Scalar.Constant or Scalar.Placed or Scalar.State or Scalar.Uniform => None,
        };
}

public closed record ReadoutFormat {
    public sealed record Measured(Rasm.UI.Editing.Quantities.Dimension Dimension) : ReadoutFormat;

    public sealed record Split(params Seq<SplitPiece> Pieces) : ReadoutFormat;

    public sealed record Named(Seq<string> Labels) : ReadoutFormat;

    public static implicit operator ReadoutFormat(Rasm.UI.Editing.Quantities.Dimension dimension) => new Measured(dimension);

    internal static Seq<SplitPiece> Clock { get; } = [new SplitPiece(NodaTime.Duration.FromMinutes(1).TotalSeconds, ":"), new SplitPiece(NodaTime.Duration.FromHours(1).TotalMinutes, ":")];
}

public sealed record SplitPiece {
    public SplitPiece(double radix, string separator) => (Radix, Separator) = (radix, separator);

    public double Radix { get; init => field = Fault.Unless(double.IsFinite(value) && value > 0d, RhinoReason.OutOfRange, value).Map(_ => value).ThrowIfFail(); }

    public string Separator { get; init; }

    public Option<int> Digits {
        get;
        init => field = value.Traverse(static digits => Fault.Unless(digits >= 0, RhinoReason.OutOfRange, digits).Map(_ => digits)).As().ThrowIfFail();
    }

    internal int Padding => Digits.IfNone(() => int.Max(0, (int)double.Ceiling(double.Log10(Radix))));
}
