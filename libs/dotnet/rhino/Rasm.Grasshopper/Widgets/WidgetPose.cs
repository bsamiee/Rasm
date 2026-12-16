using System.Globalization;
using Eto.Drawing;
using Grasshopper2.Animation;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Extensions;
using GrasshopperIO;
using GrasshopperIO.DataBase;
using Rasm.Traversals;
using Rasm.UI.Editing.Quantities;

namespace Rasm.Grasshopper.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct KnobAt(int Display, WidgetAddress At, int Position, int Component);

internal sealed record Knob(KnobAt At, string Caption, double Value, Option<Scale> Scale) {
    internal Option<(double Low, double High)> Ends
        => Scale.Map(static scale => (Low: scale.Low.At, High: scale.High.At)).Filter(static ends => double.IsFinite(ends.Low) && double.IsFinite(ends.High));

    internal long Steps(double start, double end)
        => Scale.Filter(static scale => scale.Step is > 0d and < double.PositiveInfinity).Filter(_ => Ends.IsSome)
            .Map(scale => (long)double.Round(double.Abs(end - start) / scale.Step, MidpointRounding.ToEven))
            .IfNone(0L);
}

[IoId("64770e14-c1f8-4fec-9154-5318d476e9d6")]
internal sealed record WidgetPose(HashMap<KnobAt, double> Values, string Text) : IObjectState {

    // --- [STORAGE]

    public WidgetPose(IReader reader) : this(Restored(reader), reader.String(nameof(Text))) { }

    internal static Option<WidgetPose> Held(IObjectState state)
        => state switch {
            WidgetPose own => Some(own),
            var foreign when GrasshopperIO.IO.TryGetIoId(foreign.GetType(), out Guid id) && GrasshopperIO.IO.TryGetIoId(typeof(WidgetPose), out Guid kept) && id == kept
                => Try.lift(() => new WidgetPose(((IReader)Node.Create(nameof(WidgetPose), foreign)).FindReader(nameof(WidgetPose)))).Run().ToOption(),
            _ => None,
        };

    public void Store(IWriter writer) {
        Seq<(KnobAt Key, double Value)> pairs = toSeq(Values.AsIterable());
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
        return toHashMap(toSeq(reader.Number64Array(nameof(Values)))
            .Map((value, at) => (new KnobAt(displays[at], new WidgetAddress(twigs[at], items[at]), positions[at], components[at]), value)));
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
        => Knobs(widgets).Map(knobs => knobs.Fold(0L, (most, knob) => long.Max(most, knob.Steps(
            start.Values.Find(knob.At).IfNone(knob.Value),
            end.Values.Find(knob.At).IfNone(knob.Value)))));

    public static IO<WidgetPose> Animate(Seq<WidgetInstances> widgets, WidgetPose start, WidgetPose end, long frame, long total)
        => from posed in widgets.MapM(widget => widget.Posed(
               start.Values.Map((at, value) => (Start: value, End: end.Values.Find(at).IfNone(value))),
               total switch {
                   > 1L => double.Clamp((double)frame / (total - 1L), 0d, 1d),
                   _ => 0d,
               }))
           from knobs in Knobs(widgets)
           select Of(knobs, static knob => knob.Value);

    private static IO<Seq<Knob>> Knobs(Seq<WidgetInstances> widgets) => widgets.MapM(static widget => widget.Knobs).Map(static knobs => knobs.Flatten().Strict());
}
