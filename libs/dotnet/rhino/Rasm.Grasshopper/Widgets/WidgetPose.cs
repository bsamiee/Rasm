using System.Globalization;
using Eto.Drawing;
using Grasshopper2.Animation;
using Grasshopper2.Doc;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Extensions;
using GrasshopperIO;
using GrasshopperIO.DataBase;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Skia.Editing.Quantities;

namespace Rasm.Grasshopper.Widgets;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct KnobAt(string Port, string Link, string Branch, int Item, int Component);

internal readonly record struct KnobOrdinal(int Display, int Position, int Twig, int Item, int Component) {
    internal KnobAt Archived => new(Display.ToString(CultureInfo.InvariantCulture), Position.ToString(CultureInfo.InvariantCulture),
        Twig.ToString(CultureInfo.InvariantCulture), Item, Component);
}

internal sealed record Knob(KnobAt At, KnobOrdinal Ordinal, string Caption, double Value, Option<Scale> Scale) {
    internal double Basis { get; init; } = Value;
    internal Func<QuantityFormat, double, Option<string>> Format { get; init; } =
        (format, value) => Scale.Map(scale => format.Write(scale.Notation, value));

    internal Option<(double Low, double High)> Ends
        => Scale.Map(static scale => scale.Usual.IfNone(() => (scale.Nearest(double.NegativeInfinity).At, scale.Nearest(double.PositiveInfinity).At)))
            .Filter(static ends => double.IsFinite(ends.Low) && double.IsFinite(ends.High) && ends.Low <= ends.High);

    internal long Frames(Option<double> first, Option<double> last) {
        double start = first.IfNone(Basis);
        double end = last.IfNone(Basis);
        return (from scale in Scale
                where !start.Equals(end) && scale.Step is > 0d and < double.PositiveInfinity
                select long.CreateSaturating(PoseFrame.Grid(scale, start, end).Span + 1d)).IfNone(0L);
    }
}

internal sealed record PoseFrame(Document Document, WidgetPose Start, WidgetPose End, double Progress, AnimationFrame? Frame) {
    internal Animation? Native { get; init; }

    internal bool Holds(Document? document) => ReferenceEquals(Document, document) && (Native is null || ReferenceEquals(Native, Document.Animations.Running));

    internal static double At(long frame, long total)
        => total switch {
            > 1L => (double)long.Clamp(frame, 0L, total - 1L) / (total - 1L),
            _ => 0d,
        };

    private static double Roundoff(double start, double end, double origin = 0d) {
        double reach = double.Abs(double.MaxMagnitude(origin, double.MaxMagnitude(start, end)));
        return 4d * (reach - double.BitDecrement(reach));
    }

    internal static double Delta(Scale scale, double start, double end)
        => (scale.Curve, end - start, Roundoff(start, end)) switch {
            (ScaleCurve.Periodic { Period: > 0d and < double.PositiveInfinity and var period }, var distance, var roundoff)
                => double.Ieee754Remainder(double.Ieee754Remainder(end, period) - double.Ieee754Remainder(start, period), period) switch {
                    var turn when double.Abs(turn) <= roundoff && double.IsFinite(distance) => distance,
                    var turn when double.Abs(turn) >= period / 2d - roundoff => double.CopySign(turn, distance),
                    var turn => turn,
                },
            (ScaleCurve.Linear or ScaleCurve.Log or ScaleCurve.SymmetricLog or ScaleCurve.Power or ScaleCurve.Periodic, var distance, _) => distance,
        };

    internal static (double Change, double Span, double Anchor) Grid(Scale scale, double start, double end) {
        double change = Delta(scale, start, end);
        double sign = double.CopySign(1d, change);
        double roundoff = Roundoff(start, end, scale.Origin);
        double offset = (sign * double.Ieee754Remainder(start - scale.Origin, scale.Step)) switch {
            var ahead when ahead < -roundoff => ahead + scale.Step,
            var behind => behind,
        };
        return (change, double.Ceiling((double.Abs(change) + offset - roundoff) / scale.Step),
            double.Round((start - scale.Origin - sign * offset) / scale.Step, MidpointRounding.ToEven));
    }

    internal static double Measured(Scale scale, double start, double end, double progress) {
        return progress switch {
            >= 1d => scale.Nearest(end).At,
            not > 0d => scale.Nearest(start).At,
            _ when start.Equals(end) => scale.Nearest(start).At,
            _ => scale.Nearest(scale.Step switch {
                > 0d and < double.PositiveInfinity and var step => scale.Curve is ScaleCurve.Linear or ScaleCurve.Periodic
                    ? Stepped(step) : Clamped(Warped(scale.Curve), step),
                _ => Warped(scale.Curve),
            }).At,
        };

        double Warped(ScaleCurve curve)
            => curve switch {
                ScaleCurve.Periodic => start + Delta(scale, start, end) * progress,
                ScaleCurve.Linear or ScaleCurve.Log or ScaleCurve.SymmetricLog or ScaleCurve.Power => curve.Unwarped(double.Lerp(curve.Warped(start), curve.Warped(end), progress)) switch {
                    > double.NegativeInfinity and < double.PositiveInfinity and var warped => warped,
                    _ => double.Lerp(start, end, progress),
                },
            };

        double Stepped(double step) {
            (double change, double span, double anchor) = Grid(scale, start, end);
            double sign = double.CopySign(1d, change);
            return change switch {
                0d => start,
                _ when !double.IsFinite(change) || !double.IsFinite(span) || !double.IsFinite(anchor) => Warped(scale.Curve),
                _ when span < 1d => progress < 0.5d ? start : end,
                _ => double.Round(anchor + sign * span * progress, MidpointRounding.ToEven) switch {
                    var index when sign * (index - anchor) <= 0d => start,
                    var index when sign * (index - anchor) >= span => end,
                    var index => double.FusedMultiplyAdd(index, step, scale.Origin),
                },
            };
        }

        double Clamped(double value, double step)
            => double.FusedMultiplyAdd(double.Round((value - scale.Origin) / step, MidpointRounding.ToEven), step, scale.Origin) switch {
                > double.NegativeInfinity and < double.PositiveInfinity and var grid => double.Clamp(grid, double.Min(start, end), double.Max(start, end)),
                _ => value,
            };
    }

    internal (Option<double> From, Option<double> To) Values(KnobAt at, KnobOrdinal ordinal)
        => (Start.Find(at, ordinal), End.Find(at, ordinal));
}

[IoId("64770e14-c1f8-4fec-9154-5318d476e9d6")]
internal sealed record WidgetPose(HashMap<KnobAt, double> Values, string Text) : IObjectState {
    private static readonly QuantityFormat s_format = new(CultureInfo.InvariantCulture);

    internal static WidgetPose Empty { get; } = new(HashMap<KnobAt, double>(), "");
    private bool Indexed { get; init; }

    // --- [STORAGE]

    public WidgetPose(IReader reader) : this(Restored(reader), reader.String(nameof(Text)))
        => Indexed = reader.TryRead(nameof(Indexed), !reader.HasItem(nameof(KnobAt.Port)));

    internal static Option<WidgetPose> Held(IObjectState state)
        => state switch {
            WidgetPose own => Some(own),
            var foreign when foreign.GetType().TryGetIoId(out Guid id) && typeof(WidgetPose).TryGetIoId(out Guid kept) && id == kept
                => Try.lift(() => Conversions.Required(((IReader)Node.Create(nameof(WidgetPose), foreign)).FindReader(nameof(WidgetPose)), subject: id)
                        .Map(static reader => new WidgetPose(reader))).Run()
                    .Match(Succ: static restored => Some(restored), Fail: error => Session.Failed(Fault.Of(RhinoReason.Invalid, id, inner: error)).Return(Option<WidgetPose>.None)),
            _ => None,
        };

    public void Store(IWriter writer) {
        (KnobAt Key, double Value)[] pairs = [.. Enumerable.OrderBy(Values.AsIterable(),
            static pair => pair.Key.Port, StringComparer.Ordinal)
            .ThenBy(static pair => pair.Key.Link, StringComparer.Ordinal)
            .ThenBy(static pair => pair.Key.Branch, StringComparer.Ordinal)
            .ThenBy(static pair => pair.Key.Item)
            .ThenBy(static pair => pair.Key.Component)];
        writer.StringArray(nameof(KnobAt.Port), System.Array.ConvertAll(pairs, static pair => pair.Key.Port));
        writer.StringArray(nameof(KnobAt.Link), System.Array.ConvertAll(pairs, static pair => pair.Key.Link));
        writer.StringArray(nameof(KnobAt.Branch), System.Array.ConvertAll(pairs, static pair => pair.Key.Branch));
        writer.Integer32Array(nameof(KnobAt.Item), System.Array.ConvertAll(pairs, static pair => pair.Key.Item));
        writer.Integer32Array(nameof(KnobAt.Component), System.Array.ConvertAll(pairs, static pair => pair.Key.Component));
        writer.Number64Array(nameof(Values), System.Array.ConvertAll(pairs, static pair => pair.Value));
        writer.Boolean(nameof(Indexed), Indexed);
        writer.String(nameof(Text), Text);
    }

    private static HashMap<KnobAt, double> Restored(IReader reader) {
        (string[] Ports, string[] Links, string[] Branches) labels = reader.HasItem(nameof(KnobAt.Port))
            ? (reader.StringArray(nameof(KnobAt.Port)), reader.StringArray(nameof(KnobAt.Link)), reader.StringArray(nameof(KnobAt.Branch)))
            : (Ordinals(reader, nameof(KnobOrdinal.Display)), Ordinals(reader, nameof(KnobOrdinal.Position)), Ordinals(reader, nameof(KnobOrdinal.Twig)));
        (int[] Items, int[] Components, double[] Values) columns =
            (reader.Integer32Array(nameof(KnobAt.Item)), reader.Integer32Array(nameof(KnobAt.Component)), reader.Number64Array(nameof(Values)));
        return (from sized in Fault.Unless(Seq(labels.Ports.Length, labels.Links.Length, labels.Branches.Length, columns.Items.Length, columns.Components.Length)
                    .ForAll(length => length == columns.Values.Length), RhinoReason.Mismatched, nameof(WidgetPose))
                from finite in Fault.Unless(System.Array.TrueForAll(columns.Values, double.IsFinite), RhinoReason.Invalid, nameof(Values))
                let rows = toSeq(columns.Values).Map((value, at) => (Key: new KnobAt(labels.Ports[at], labels.Links[at], labels.Branches[at],
                    columns.Items[at], columns.Components[at]), value)).Strict()
                from unique in Conversions.Unique(rows, static row => row.Key)
                select toHashMap(unique)).ThrowIfFail();
    }

    private static string[] Ordinals(IReader reader, Name name)
        => System.Array.ConvertAll(reader.Integer32Array(name), static value => value.ToString(CultureInfo.InvariantCulture));

    // --- [DISPLAY]

    public void Display(Context context, RectangleF bounds, Color background) {
        Font font = StandardFonts.Mono();
        context.Graphics.DrawAnchoredText(font, background.Contrast(),
            context.Graphics.MeasureString(font, Text).Width <= bounds.Width
                ? Text : string.Create(CultureInfo.CurrentCulture, $"{Values.Count} values"),
            TextAnchor.CentreMiddle, bounds.Centre());
    }

    public override string ToString() => Text;

    // --- [POSES]

    internal Option<double> Find(KnobAt at, KnobOrdinal ordinal) => Values.Find(Indexed ? ordinal.Archived : at);

    internal static WidgetPose Of(Seq<Knob> knobs, Func<Knob, double> value) {
        Seq<(Knob Knob, double Value)> shown = knobs.Map(knob => (Knob: knob, Value: value(knob))).Strict();
        return new(toHashMap(shown.Map(static entry => (entry.Knob.At, entry.Value))),
            string.Join(", ", shown.Map(static entry => entry.Knob.Caption + " " + entry.Knob.Format(s_format, entry.Value)
                .IfNone(() => entry.Value.ToString("G6", CultureInfo.InvariantCulture)))));
    }

    internal static (WidgetPose Current, WidgetPose Lowest, WidgetPose Highest) Read(Seq<Knob> knobs)
        => (Of(knobs, static knob => knob.Value),
            Of(knobs, static knob => knob.Ends.Map(static ends => ends.Low).IfNone(knob.Value)),
            Of(knobs, static knob => knob.Ends.Map(static ends => ends.High).IfNone(knob.Value)));

    internal static long Frames(Seq<Knob> knobs, WidgetPose start, WidgetPose end)
        => knobs.Map(knob => knob.Frames(start.Find(knob.At, knob.Ordinal), end.Find(knob.At, knob.Ordinal))).Max(0L);
}
