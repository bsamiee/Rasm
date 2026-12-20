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
using Rasm.Presentation.Editing.Quantities;

namespace Rasm.Grasshopper.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct KnobAt(string Port, string Link, string Branch, int Item, int Component);

internal readonly record struct KnobOrdinal(int Display, int Position, int Twig, int Item, int Component) {
    internal KnobAt Archived => new(Display.ToString(CultureInfo.InvariantCulture), Position.ToString(CultureInfo.InvariantCulture),
        Twig.ToString(CultureInfo.InvariantCulture), Item, Component);
}

internal sealed record Knob(KnobAt At, KnobOrdinal Ordinal, string Caption, double Value, Option<Scale> Scale) {
    internal Option<(double Low, double High)> Ends
        => Scale.Map(static scale => scale.Usual.IfNone(() => (Low: scale.Signed ? -scale.High.At : scale.Low.At, High: scale.High.At)))
            .Filter(static ends => double.IsFinite(ends.Low) && double.IsFinite(ends.High) && ends.Low <= ends.High);

    internal long Frames(double start, double end)
        => Scale.Filter(static scale => scale.Step is > 0d and < double.PositiveInfinity)
            .Filter(_ => !start.Equals(end))
            .Map(scale => long.CreateSaturating(double.Ceiling(double.Abs(PoseFrame.Delta(scale, start, end)) / scale.Step) + 1d))
            .IfNone(0L);
}

internal sealed record PoseFrame(Document Document, WidgetPose Start, WidgetPose End, double Progress, AnimationFrame? Frame) {
    internal Animation? Native { get; init; }

    internal bool Holds(Document? document) => ReferenceEquals(Document, document) && (Native is null || ReferenceEquals(Native, Document.Animations.Running));

    internal static double At(long frame, long total)
        => total switch {
            > 1L => (double)long.Clamp(frame, 0L, total - 1L) / (total - 1L),
            _ => 0d,
        };

    internal static double Delta(Scale scale, double start, double end)
        => (scale.Curve, end - start) switch {
            (ScaleCurve.Periodic { Period: > 0d and < double.PositiveInfinity and var period }, > double.NegativeInfinity and < double.PositiveInfinity and var distance)
                => double.Ieee754Remainder(distance, period) switch {
                    0d => distance,
                    var shorter => shorter,
                },
            (ScaleCurve.Periodic { Period: > 0d and < double.PositiveInfinity and var period }, _)
                => double.Ieee754Remainder(double.Ieee754Remainder(end, period) - double.Ieee754Remainder(start, period), period),
            (_, var distance) => distance,
        };

    internal static Option<(double From, double To)> Between(Option<double> start, Option<double> end)
        => (start || end).Map(from => (from, end.IfNone(from)));

    internal Option<(double From, double To)> Values(KnobAt at, KnobOrdinal ordinal) => Between(Start.Find(at, ordinal), End.Find(at, ordinal));
}

[IoId("64770e14-c1f8-4fec-9154-5318d476e9d6")]
internal sealed record WidgetPose(HashMap<KnobAt, double> Values, string Text) : IObjectState {
    private static readonly QuantityFormat s_format = new(CultureInfo.InvariantCulture);

    internal static WidgetPose Empty { get; } = new(HashMap<KnobAt, double>(), string.Empty);
    private bool Indexed { get; init; }

    // --- [STORAGE]

    public WidgetPose(IReader reader) : this(Restored(reader), reader.String(nameof(Text)))
        => Indexed = !reader.HasItem(nameof(KnobAt.Port)) || reader.HasItem(nameof(Indexed)) && reader.Boolean(nameof(Indexed));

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
        (KnobAt Key, double Value)[] pairs = [.. Values.AsIterable()
            .OrderBy(static pair => pair.Key.Port, StringComparer.Ordinal)
            .ThenBy(static pair => pair.Key.Link, StringComparer.Ordinal)
            .ThenBy(static pair => pair.Key.Branch, StringComparer.Ordinal)
            .ThenBy(static pair => pair.Key.Item)
            .ThenBy(static pair => pair.Key.Component)];
        writer.StringArray(nameof(KnobAt.Port), Array.ConvertAll(pairs, static pair => pair.Key.Port));
        writer.StringArray(nameof(KnobAt.Link), Array.ConvertAll(pairs, static pair => pair.Key.Link));
        writer.StringArray(nameof(KnobAt.Branch), Array.ConvertAll(pairs, static pair => pair.Key.Branch));
        writer.Integer32Array(nameof(KnobAt.Item), Array.ConvertAll(pairs, static pair => pair.Key.Item));
        writer.Integer32Array(nameof(KnobAt.Component), Array.ConvertAll(pairs, static pair => pair.Key.Component));
        writer.Number64Array(nameof(Values), Array.ConvertAll(pairs, static pair => pair.Value));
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
                from finite in Fault.Unless(Array.TrueForAll(columns.Values, double.IsFinite), RhinoReason.Invalid, nameof(Values))
                let rows = toSeq(columns.Values).Map((value, at) => (Key: new KnobAt(labels.Ports[at], labels.Links[at], labels.Branches[at],
                    columns.Items[at], columns.Components[at]), value)).Strict()
                from unique in Conversions.Unique(rows, static row => row.Key)
                select toHashMap(unique)).ThrowIfFail();
    }

    private static string[] Ordinals(IReader reader, Name name)
        => Array.ConvertAll(reader.Integer32Array(name), static value => value.ToString(CultureInfo.InvariantCulture));

    public void Display(Context context, RectangleF bounds, Color background) {
        var font = StandardFonts.Mono();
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
            string.Join(", ", shown.Map(static entry => $"{entry.Knob.Caption} {entry.Knob.Scale
                .Map(scale => s_format.Write(scale.Notation, entry.Value))
                .IfNone(() => entry.Value.ToString("G6", CultureInfo.InvariantCulture))}")));
    }

    internal static (WidgetPose Current, WidgetPose Lowest, WidgetPose Highest) Read(Seq<Knob> knobs)
        => (Of(knobs, static knob => knob.Value),
            Of(knobs, static knob => knob.Ends.Map(static ends => ends.Low).IfNone(knob.Value)),
            Of(knobs, static knob => knob.Ends.Map(static ends => ends.High).IfNone(knob.Value)));

    internal static long Frames(Seq<Knob> knobs, WidgetPose start, WidgetPose end)
        => knobs.Choose(knob => PoseFrame.Between(start.Find(knob.At, knob.Ordinal), end.Find(knob.At, knob.Ordinal))
            .Map(values => knob.Frames(values.From, values.To))).Max(0L);
}
