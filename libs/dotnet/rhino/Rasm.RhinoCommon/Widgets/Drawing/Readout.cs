using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;
using Rhino.DocObjects;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets.Drawing;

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
    private static readonly ReadoutFormat s_angle = new Notation.Angle();

    public static Readout Of(ReadoutText text) => new(text.Runs);

    public static Readout Of(Scalar value, ReadoutFormat format) => new(new ReadoutRun.Value(value, format));

    public static Readout Length(Scalar value, Option<int> places = default)
        => Of(value, places.Map<ReadoutFormat>(static digits => new ReadoutFormat.Measured(new Notation.Spatial { Places = digits })).IfNone(s_length));

    public static Readout Angle(Scalar value, Option<int> places = default)
        => Of(value, places.Map<ReadoutFormat>(static digits => new ReadoutFormat.Measured(new Notation.Angle { Places = digits })).IfNone(s_angle));

    public static implicit operator Readout(string text) => new(new ReadoutRun.Text(text));

    public static implicit operator Readout(Bound value) => Of($"{value}");

    public static Readout operator +(Readout left, Readout right) => new(left.Runs + right.Runs);

    public Readout Shown(Scalar when) => new(Runs.Map(run => run with { When = run.When * when }).Strict());

    public Readout Sized(Scalar points) => new(Runs.Map(run => run with { Size = points }).Strict());

    public Readout Weighted(Font.FontWeight weight) => new(Runs.Map(run => run with { Weight = weight }).Strict());

    public Readout Accented(Scalar accent) => new(Runs.Map(run => run with { Accent = accent }).Strict());

    internal SKSize Measured(SolvedTheme theme, WidgetStyle style) {
        QuantityFormat format = theme.Host.Format;
        TextFace face = style.Typeface(WidgetStyle.DefaultFace(Some(theme)));
        float size = (float)style.FontSize.Map(static value => value.Value(ScalarScope.Still)).IfNone(theme.Typed(TypeRole.Note).Size);
        Seq<(string Text, TextFace Face)> runs =
            from row in WrittenRuns(format, ScalarScope.Still)
            let lettered = row.Run is ReadoutRun.Text ? TextFace.Empty : TextFace.Tabular
            let weight = row.Run.Weight.Map(WidgetStyle.FaceWeight)
            let extent = row.Run.Size.Map(static value => (float)value.Value(ScalarScope.Still)).Filter(static points => points is > 0f and < float.PositiveInfinity)
            select (Text: style.Uppercase.IfNone(false) ? row.Text.ToUpper(format.Culture) : row.Text,
                Face: weight.IsSome || extent.IsSome ? lettered with { Weight = weight, Size = extent } : lettered);
        return theme.Host.Shaping.Measure(runs, face, size, format.Culture).Advance;
    }

    public string Written(QuantityFormat format, ScalarScope scope)
        => string.Concat(WrittenRuns(format, scope).Map(static row => row.Text));

    private Seq<(ReadoutRun Run, string Text)> WrittenRuns(QuantityFormat format, ScalarScope scope)
        => Runs.Filter(run => run.When.Value(scope) > 0d).Choose(run => (run switch {
            ReadoutRun.Text { Content: var content } => Some(content),
            ReadoutRun.Value { Of: var value, Format: var shown } => shown.Written(format, value.Value(scope)),
            ReadoutRun.Field { Of: var value, Format: var shown } => shown.Written(format, scope.Component(value, 0)),
            ReadoutRun.Displacement => None,
        }).Map(text => (Run: run, Text: text)));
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
            .Map(codec => codec.Rows.Map((row, index) => (ReadoutRun)new ReadoutRun.Value(value.Number(index), row.Format)).Intersperse(s_comma))
            .IfFail(_ => value.Text.Map<ReadoutRun>(static text => new ReadoutRun.Text(text)).ToSeq());

    public void AppendFormatted(string text) => AppendLiteral(text);

    public void AppendFormatted(Readout value) => Runs += value.Runs;

    public void AppendFormatted(Scalar value) => Runs = Runs.Add(new ReadoutRun.Value(value, FormatOf(value).IfNone(s_plain)));

    private static Option<ReadoutFormat> FormatOf(Scalar scalar)
        => scalar switch {
            Scalar.Read { Of: var bound, Component: var component } => BoundComponents.For(bound).ToOption().Bind(codec => codec.Rows.At(component).Map(static row => row.Format)),
            Scalar.Applied { Left: var left, Right: var right } => FormatOf(left) || FormatOf(right),
            Scalar.Constant or Scalar.Pane or Scalar.Placed or Scalar.PointAt or Scalar.Projected or Scalar.Proximity or Scalar.State or Scalar.Seen or Scalar.Taken or Scalar.Uniform
                or Scalar.ViewportPoint or Scalar.StateWeight => None,
        };
}

public closed record ReadoutFormat {
    public sealed record Measured(Notation Notation) : ReadoutFormat;

    public sealed record Split(params Seq<SplitPiece> Pieces) : ReadoutFormat;

    public sealed record Named(Seq<string> Labels) : ReadoutFormat;

    public static implicit operator ReadoutFormat(Notation notation) => new Measured(notation);

    public static Seq<SplitPiece> Clock { get; } = [
        new SplitPiece(NodaTime.Duration.FromHours(1).TotalMinutes, ":"),
        new SplitPiece(NodaTime.Duration.FromMinutes(1).TotalSeconds, ":"),
    ];

    internal Option<string> Written(QuantityFormat format, double value)
        => Conversions.Present(value).Bind(at => this switch {
            Measured { Notation: var notation } => Some(format.Write(notation, at)),
            Named { Labels: var labels } => labels.Nearest(at),
            Split { Pieces: var pieces } => Some(Pieced(format, at, pieces)),
        });

    private static string Pieced(QuantityFormat format, double value, Seq<SplitPiece> pieces) {
        double rounded = double.Round(value, MidpointRounding.AwayFromZero);
        (string text, double rest) = pieces.FoldBack((Text: "", Carry: double.Abs(rounded)), (held, piece) => (
            Text: string.Concat(piece.Separator, double.Floor(held.Carry % piece.Radix).ToString("F0", format.Culture).PadLeft(piece.Padding, '0'), held.Text),
            Carry: double.Floor(held.Carry / piece.Radix)));
        return string.Concat(rounded < 0d ? format.Culture.NumberFormat.NegativeSign : "", rest.ToString("F0", format.Culture), text);
    }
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
