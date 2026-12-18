using System.Globalization;
using Eto.Drawing;
using Grasshopper2.Animation;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Extensions;
using GrasshopperIO;
using GrasshopperIO.DataBase;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rasm.UI.Editing.Quantities;

namespace Rasm.Grasshopper.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct KnobAt(int Display, WidgetAddress At, int Position, int Component);

internal sealed record Knob(KnobAt At, string Caption, double Value, Option<Scale> Scale) {
    internal Option<(double Low, double High)> Ends
        => Scale.Map(static scale => (Low: scale.Low.At, High: scale.High.At)).Filter(static ends => double.IsFinite(ends.Low) && double.IsFinite(ends.High));

    internal long Frames(double start, double end)
        => Scale.Filter(static scale => scale.Step is > 0d and < double.PositiveInfinity)
            .Filter(_ => Ends.IsSome && double.IsFinite(start) && double.IsFinite(end) && !start.Equals(end))
            .Map(scale => long.CreateSaturating(double.Ceiling(double.Abs(end - start) / scale.Step) + 1d))
            .IfNone(0L);
}

[IoId("64770e14-c1f8-4fec-9154-5318d476e9d6")]
internal sealed record WidgetPose(HashMap<KnobAt, double> Values, string Text) : IObjectState {

    // --- [STORAGE]

    public WidgetPose(IReader reader) : this(Restored(reader), reader.String(nameof(Text))) { }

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
        Seq<(KnobAt Key, double Value)> pairs = toSeq(Values.AsIterable()).Strict();
        writer.Integer32Array(nameof(KnobAt.Display), [.. pairs.Map(static pair => pair.Key.Display)]);
        writer.Integer32Array(nameof(WidgetAddress.Twig), [.. pairs.Map(static pair => pair.Key.At.Twig)]);
        writer.Integer32Array(nameof(WidgetAddress.Item), [.. pairs.Map(static pair => pair.Key.At.Item)]);
        writer.Integer32Array(nameof(KnobAt.Position), [.. pairs.Map(static pair => pair.Key.Position)]);
        writer.Integer32Array(nameof(KnobAt.Component), [.. pairs.Map(static pair => pair.Key.Component)]);
        writer.Number64Array(nameof(Values), [.. pairs.Map(static pair => pair.Value)]);
        writer.String(nameof(Text), Text);
    }

    private static HashMap<KnobAt, double> Restored(IReader reader) {
        int[] displays = reader.Integer32Array(nameof(KnobAt.Display));
        int[] twigs = reader.Integer32Array(nameof(WidgetAddress.Twig));
        int[] items = reader.Integer32Array(nameof(WidgetAddress.Item));
        int[] positions = reader.Integer32Array(nameof(KnobAt.Position));
        int[] components = reader.Integer32Array(nameof(KnobAt.Component));
        double[] values = reader.Number64Array(nameof(Values));
        return (from sized in Fault.Unless(Seq(displays, twigs, items, positions, components).ForAll(column => column.Length == values.Length),
                    RhinoReason.Mismatched, (displays.Length, twigs.Length, items.Length, positions.Length, components.Length, values.Length))
                let rows = toSeq(values).Map((value, at) => (Key: new KnobAt(displays[at], new WidgetAddress(twigs[at], items[at]), positions[at], components[at]), value)).Strict()
                from unique in Conversions.Unique(rows, static row => row.Key)
                select toHashMap(unique)).ThrowIfFail();
    }

    public void Display(Context context, RectangleF bounds, Color background)
        => context.Graphics.DrawAnchoredText(StandardFonts.Mono(), background.Contrast(), Text, TextAnchor.CentreMiddle, bounds.Centre());

    // --- [POSES]

    public static WidgetPose Of(Seq<Knob> knobs, Func<Knob, double> value) {
        Seq<(Knob Knob, double Value)> shown = knobs.Map(knob => (Knob: knob, Value: value(knob))).Strict();
        return new(
            toHashMap(shown.Map(static entry => (entry.Knob.At, entry.Value))),
            string.Join(", ", shown.Map(static entry => string.Create(CultureInfo.InvariantCulture, $"{entry.Knob.Caption} {entry.Value}"))));
    }

    public static IO<(WidgetPose Current, WidgetPose Lowest, WidgetPose Highest)> Read(Seq<WidgetInstances> widgets)
        => Knobs(widgets).Map(static knobs => (
            Of(knobs, static knob => knob.Value),
            Of(knobs, static knob => knob.Ends.Map(static ends => ends.Low).IfNone(knob.Value)),
            Of(knobs, static knob => knob.Ends.Map(static ends => ends.High).IfNone(knob.Value))));

    public static IO<long> Frames(Seq<WidgetInstances> widgets, WidgetPose start, WidgetPose end)
        => Knobs(widgets).Map(knobs => knobs.Map(knob => knob.Frames(start.Values.Find(knob.At).IfNone(knob.Value),
            end.Values.Find(knob.At).IfNone(knob.Value))).Max(0L));

    public static IO<WidgetPose> Animate(Seq<WidgetInstances> widgets, WidgetPose start, WidgetPose end, long frame, long total) {
        double fraction = total > 1L ? double.Clamp((double)frame / (total - 1L), 0d, 1d) : 0d;
        HashMap<KnobAt, (double Start, double End)> values = start.Values.Map((at, value) => (value, end.Values.Find(at).IfNone(value)));
        return from posed in widgets.MapM(widget => widget.Posed(values, fraction))
               from knobs in Knobs(widgets)
               select Of(knobs, static knob => knob.Value);
    }

    private static IO<Seq<Knob>> Knobs(Seq<WidgetInstances> widgets) => widgets.MapM(static widget => widget.Knobs).Map(static knobs => knobs.Flatten().Strict());
}
