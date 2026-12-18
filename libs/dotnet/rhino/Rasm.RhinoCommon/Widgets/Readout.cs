using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ReadoutRun {
    public Scalar When { get; init; } = 1d;
    public Option<Scalar> Size { get; init; }
    public Scalar Accent { get; init; } = 0d;
    public Scalar Refused { get; init; } = 0d;
    public Option<Font.FontWeight> Weight { get; init; }

    public sealed record Text(string Content) : ReadoutRun;

    public sealed record Value(Scalar Of, ReadoutFormat Format) : ReadoutRun;

    public sealed record Field(Bound Of, ReadoutFormat Format) : ReadoutRun {
        public Option<char> Accelerator { get; init; }
    }
    public sealed record Displacement : ReadoutRun;
}

public sealed record Readout(params Seq<ReadoutRun> Runs) {
    private static readonly ReadoutFormat s_length = Scale.Length.Notation;

    public static Readout Of(ReadoutText text) => new(text.Runs);

    public static Readout Length(Scalar value) => new(new ReadoutRun.Value(value, s_length));

    public static implicit operator Readout(string text) => new(new ReadoutRun.Text(text));

    public static implicit operator Readout(Bound value) => Of($"{value}");

    public static Readout operator +(Readout left, Readout right) => new(left.Runs + right.Runs);

    public Readout Shown(Scalar when) => new(Runs.Map(run => run with { When = run.When * when }).Strict());

    public Readout Sized(Scalar points) => new(Runs.Map(run => run with { Size = Some(points) }).Strict());

    public Readout Weighted(Font.FontWeight weight) => new(Runs.Map(run => run with { Weight = weight }).Strict());

    internal string Written(QuantityFormat format, ScalarScope scope)
        => string.Concat(Runs.Filter(run => run.When.Value(scope) > 0d).Choose(run => run switch {
            ReadoutRun.Text { Content: var content } => Some(content),
            ReadoutRun.Value { Of: var value, Format: var shown } => Some(value.Value(scope)).Filter(Rhino.RhinoMath.IsValidDouble).Bind(at => Formatted(format, shown, at)),
            ReadoutRun.Field field => Some(new Readout(new ReadoutRun.Value(field.Of.Number(), field.Format)).Written(format, scope)),
            ReadoutRun.Displacement => None,
        }));

    private static Option<string> Formatted(QuantityFormat format, ReadoutFormat shown, double at)
        => shown switch {
            ReadoutFormat.Measured { Notation: var notation } => Some(format.Write(notation, at)),
            ReadoutFormat.Named { Labels: var labels } => labels.Nearest(at),
            ReadoutFormat.Split { Pieces: var pieces } => Some(Pieced(format, at, pieces)),
        };

    private static string Pieced(QuantityFormat format, double value, Seq<SplitPiece> pieces) {
        (string text, double rest) = pieces.Fold((Text: "", Remaining: double.Round(double.Abs(value), MidpointRounding.AwayFromZero)), (held, piece) => (
                Text: string.Concat(piece.Separator, double.Floor(held.Remaining % piece.Radix).ToString("F0", format.Culture).PadLeft(piece.Padding, '0'), held.Text),
                Remaining: double.Floor(held.Remaining / piece.Radix)));
        return string.Concat(double.Round(value, MidpointRounding.AwayFromZero) < 0d ? format.Culture.NumberFormat.NegativeSign : "", rest.ToString("F0", format.Culture), text);
    }
}

[InterpolatedStringHandler]
public ref struct ReadoutText {
    private static readonly ReadoutFormat s_plain = Scale.Free.Notation;
    private static readonly ReadoutRun s_comma = new ReadoutRun.Text(", ");

    public ReadoutText(int _, int __) : this() { }

    internal Seq<ReadoutRun> Runs { readonly get; private set; }

    public void AppendLiteral(string text) => Runs = Runs.Add(new ReadoutRun.Text(text));

    [OverloadResolutionPriority(1)]
    public void AppendFormatted(Bound value)
        => Runs += BoundComponents.For(value)
            .Map(codec => codec.Formats(value).Map((format, index) => (ReadoutRun)new ReadoutRun.Value(value.Number(index), format)).Intersperse(s_comma))
            .IfFail(_ => value.Text.Map<ReadoutRun>(static text => new ReadoutRun.Text(text)).ToSeq());

    public void AppendFormatted(string text) => AppendLiteral(text);

    public void AppendFormatted(Readout value) => Runs += value.Runs;

    public void AppendFormatted(Scalar value) => Runs = Runs.Add(new ReadoutRun.Value(value, FormatOf(value).IfNone(s_plain)));

    private static Option<ReadoutFormat> FormatOf(Scalar scalar)
        => scalar switch {
            Scalar.Read { Of: var bound, Component: var component } => BoundComponents.For(bound).ToOption().Bind(codec => codec.Formats(bound).At(component)),
            Scalar.Applied { Left: var left, Right: var right } => FormatOf(left) || FormatOf(right),
            Scalar.Constant or Scalar.Pane or Scalar.Placed or Scalar.PointAt or Scalar.Proximity or Scalar.State or Scalar.Seen or Scalar.Taken or Scalar.Uniform => None,
        };
}

public closed record ReadoutFormat {
    public sealed record Measured(Notation Notation) : ReadoutFormat;

    public sealed record Split(params Seq<SplitPiece> Pieces) : ReadoutFormat;

    public sealed record Named(Seq<string> Labels) : ReadoutFormat;

    public static implicit operator ReadoutFormat(Notation notation) => new Measured(notation);

    internal static Seq<SplitPiece> Clock { get; } = [new SplitPiece(NodaTime.Duration.FromMinutes(1).TotalSeconds, ":"),
        new SplitPiece(NodaTime.Duration.FromHours(1).TotalMinutes, ":")];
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
